#!/usr/bin/env bash
set -euo pipefail

API="https://graph.microsoft.com/rp/product-ingestion"
VERSION="${MARKETPLACE_API_VERSION:-2026-11-01}"
SCHEMA="https://schema.mp.microsoft.com/schema"
PRODUCT="product/${MARKETPLACE_PRODUCT_ID}"

# Explicit allowlist of Partner Center external plan IDs.
PLAN_EXTERNAL_IDS=$(jq -ce '
    if type == "array" and length > 0 and
       all(.[]; type == "string" and length > 0) and
       (length == (unique | length))
    then sort
    else error("MARKETPLACE_PLAN_IDS must be a nonempty JSON array of unique plan IDs")
    end
' <<< "${MARKETPLACE_PLAN_IDS:?Set MARKETPLACE_PLAN_IDS}")

log() {
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*"
}

authenticate() {
    log "Authenticating to Microsoft Partner Center"
    TOKEN=$(curl -fsS \
        -X POST \
        "https://login.microsoftonline.com/${MARKETPLACE_TENANT_ID}/oauth2/v2.0/token" \
        --data-urlencode "grant_type=client_credentials" \
        --data-urlencode "client_id=${MARKETPLACE_CLIENT_ID}" \
        --data-urlencode "client_secret=${MARKETPLACE_CLIENT_SECRET}" \
        --data-urlencode 'scope=https://graph.microsoft.com/.default' \
        | jq -er '.access_token')
    echo "::add-mask::$TOKEN"
}

api_get() {
    local endpoint="$1"
    curl --fail-with-body --silent --show-error \
        -H "Authorization: Bearer $TOKEN" \
        "$API/$endpoint?\$version=$VERSION"
}

api_post() {
    local endpoint="$1"
    local payload="$2"
    curl --fail-with-body --silent --show-error \
        -X POST \
        -H "Authorization: Bearer $TOKEN" \
        -H "Content-Type: application/json" \
        --data-binary "@$payload" \
        "$API/$endpoint?\$version=$VERSION"
}

submit() {
    log "Preparing Azure Marketplace submission"
    CHART_VERSION=$(git show \
        "${RELEASE_SHA}:charts/caddy-ingress-controller/Chart.yaml" \
        | yq -r '.version')
    if [[ ! "$CHART_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        log "ERROR: Invalid CNAB version: $CHART_VERSION"
        exit 1
    fi
    log "CNAB version: $CHART_VERSION"
    # Retrieve the actual CNAB bundle digest from ACR.
    CNAB_DIGEST=$(az acr manifest show-metadata \
        --registry "$ACR_REGISTRY_NAME" \
        --name "${MARKETPLACE_CNAB_REPOSITORY}:${CHART_VERSION}" \
        --query digest \
        --output tsv)
    if [[ ! "$CNAB_DIGEST" =~ ^sha256:[a-f0-9]{64}$ ]]; then
        log "ERROR: Invalid or missing CNAB digest"
        exit 1
    fi
    log "CNAB digest: $CNAB_DIGEST"
    # Retrieve the draft offer configuration.
    curl --fail-with-body --silent --show-error \
        -H "Authorization: Bearer $TOKEN" \
        "$API/resource-tree/${PRODUCT}?targetType=draft&\$version=$VERSION" \
        > marketplace-resources.json
    # Retrieve the currently published offer configuration.
    curl --fail-with-body --silent --show-error \
        -H "Authorization: Bearer $TOKEN" \
        "$API/resource-tree/${PRODUCT}?targetType=live&\$version=$VERSION" \
        > marketplace-live-resources.json
    # Inspect CNAB references currently known to Marketplace.
    for environment in draft live; do
        case "$environment" in
            draft)
                resource_file="marketplace-resources.json"
                ;;
            live)
                resource_file="marketplace-live-resources.json"
                ;;
        esac
        log "Existing CNAB references in ${environment} environment"
        jq '
            .resources[]
            | select(
                ."$schema" |
                contains("/container-plan-technical-configuration/")
            )
            | {
                plan,
                bundleCount: (.cnabReferences | length),
                bundles: [
                    .cnabReferences[] | {
                        registryName,
                        repositoryName,
                        tag,
                        digest
                    }
                ]
            }
        ' "$resource_file"
    done
    # Avoid starting another publication while one is active.
    api_get "submission/${MARKETPLACE_PRODUCT_ID}" \
        > marketplace-submissions.json
    if jq -e '
        any(.value[];
            .status == "running" or
            .status == "notStarted"
        )
    ' marketplace-submissions.json >/dev/null; then
        log "ERROR: Another Marketplace submission is active"
        exit 1
    fi
    # Resolve external plan IDs to durable IDs and preserve
    # published CNAB references without accumulating draft bundles.
    jq -e \
        --argjson names "$PLAN_EXTERNAL_IDS" \
        --arg product "$PRODUCT" \
        --arg registry "$ACR_REGISTRY_NAME" \
        --arg repo "$MARKETPLACE_CNAB_REPOSITORY" \
        --arg tag "$CHART_VERSION" \
        --arg digest "$CNAB_DIGEST" \
        --slurpfile live marketplace-live-resources.json '
        def exactly_one($message):
            if length == 1 then .[0] else error($message) end;
        def cnab_ref:
            {
                tenantId,
                subscriptionId,
                resourceGroupName,
                registryName,
                repositoryName,
                tag,
                digest
            };
        .resources as $resources
        | $live[0].resources as $live_resources
        | [
            $names[] as $name
            # Resolve the external plan ID.
            | ($resources | map(select(
                (."$schema" | contains("/plan/")) and
                .product == $product and
                .identity.externalId == $name
            )) | exactly_one(
                "Missing or ambiguous plan: " + $name
            )) as $plan
            # Retrieve the draft technical configuration.
            | ($resources | map(select(
                (."$schema" |
                    contains("/container-plan-technical-configuration/")) and
                .product == $product and
                .plan == $plan.id
            )) | exactly_one(
                "Missing or ambiguous technical configuration: " + $name
            )) as $draft_config
            # Retrieve the published technical configuration.
            | ($live_resources | map(select(
                (."$schema" |
                    contains("/container-plan-technical-configuration/")) and
                .product == $product and
                .plan == $plan.id
            )) | exactly_one(
                "Missing or ambiguous live configuration: " + $name
            )) as $live_config
            # Preserve published references only.
            | ($live_config.cnabReferences |
                map(cnab_ref)) as $published
            # Retrieve the configured ACR location.
            | [
                $draft_config.cnabReferences[]
                | select(
                    .registryName == $registry and
                    .repositoryName == $repo
                )
            ] as $matches
            # Prevent reuse of a version with a different digest.
            | if any(($matches + $published)[];
                .registryName == $registry and
                .repositoryName == $repo and
                .tag == $tag and
                .digest != $digest
            ) then
                error(
                    "CNAB version already exists with a different digest: "
                    + $name
                )
            else . end
            # Construct the new CNAB reference.
            | (
                $matches
                | map({
                    tenantId,
                    subscriptionId,
                    resourceGroupName,
                    registryName,
                    repositoryName
                })
                | unique
                | exactly_one(
                    "Missing or ambiguous ACR location: " + $name
                )
                | . + {
                    tag: $tag,
                    digest: $digest
                }
            ) as $ref
            # Preserve all published CNAB bundles and introduce
            # only the intended new bundle for this publication.
            | {
                "$schema": $draft_config."$schema",
                id: $draft_config.id,
                product: $draft_config.product,
                plan: $draft_config.plan,
                clusterExtensionType:
                    $draft_config.clusterExtensionType,
                cnabReferences: (($published + [$ref]) | unique)
            }
        ]
        | if (map(.plan) | unique | length) == ($names | length)
        then .
        else error("Plan IDs did not resolve uniquely")
        end
    ' marketplace-resources.json > updated-plans.json || {
        log "ERROR: Unable to prepare every requested plan"
        return 1
    }
    log "Prepared plan updates: $(jq -c 'map(.plan)' updated-plans.json)"
    # Validate that every plan preserves its published CNAB
    # references and introduces exactly one intended new bundle.
    if ! jq -e \
        --argjson names "$PLAN_EXTERNAL_IDS" \
        --arg tag "$CHART_VERSION" \
        --arg digest "$CNAB_DIGEST" \
        --arg registry "$ACR_REGISTRY_NAME" \
        --arg repo "$MARKETPLACE_CNAB_REPOSITORY" \
        --slurpfile live marketplace-live-resources.json '
        def cnab_ref:
            {
                tenantId,
                subscriptionId,
                resourceGroupName,
                registryName,
                repositoryName,
                tag,
                digest
            };
        type == "array" and
        length == ($names | length) and
        (map(.plan) | unique | length) == ($names | length) and
        all(.[]; . as $update
            # Resolve the published configuration for this plan.
            | [
                $live[0].resources[]
                | select(
                    (."$schema" |
                        contains("/container-plan-technical-configuration/")) and
                    .product == $update.product and
                    .plan == $update.plan
                )
            ] as $configs
            | if ($configs | length) != 1 then
                false
            else
                # Normalize the published and outgoing references.
                ($configs[0].cnabReferences |
                    map(cnab_ref)) as $published
                | ($update.cnabReferences |
                    map(cnab_ref)) as $outgoing
                # Identify references not already published.
                | ($outgoing - $published) as $new
                # No published references may be removed.
                | (($published - $outgoing) | length) == 0 and
                # Duplicate references are prohibited.
                ($outgoing | length) ==
                    ($outgoing | unique | length) and
                # Exactly one unpublished bundle is permitted.
                ($new | length) == 1 and
                # The new bundle must match the intended release.
                all($new[];
                    .tag == $tag and
                    .digest == $digest and
                    .registryName == $registry and
                    .repositoryName == $repo
                )
            end
        )
    ' updated-plans.json >/dev/null; then
        log "ERROR: Invalid CNAB references in plan updates"
        log "Published bundles must be preserved and exactly one new bundle introduced per plan"
        exit 1
    fi
    log "Validated preservation of all published CNAB bundles"
    log "Validated exactly one new CNAB bundle per plan"
    # Log the intended publication without exposing authentication credentials.
    jq 'map({
        plan,
        clusterExtensionType,
        cnabReferences: [
            .cnabReferences[] | {
                registryName,
                repositoryName,
                tag,
                digest
            }
        ]
    })' updated-plans.json
    # Construct the applicable container submission modules.
    SOURCES=$(jq -c '
        ["property", "listing", "plans", "availability"] +
        (
            if any(.resources[];
                ."$schema" | contains("/reseller/")
            ) then ["resell"] else [] end
        )
        | map({module: ., branch: "main"})
    ' marketplace-resources.json)
    # Update the plan and submit it for preview certification.
    jq -n \
        --arg schema "$SCHEMA" \
        --arg version "$VERSION" \
        --arg product "$PRODUCT" \
        --argjson sources "$SOURCES" \
        --slurpfile plans updated-plans.json '
        {
            "$schema": (
                $schema + "/configure/" + $version
            ),
            resources: ($plans[0] + [
                {
                    "$schema": (
                        $schema + "/submission/" + $version
                    ),
                    product: $product,
                    target: {
                        targetType: "preview"
                    },
                    sources: $sources
                }
            ])
        }
    ' > marketplace-request.json
    log "Submitting offer to Microsoft Marketplace"
    api_post configure marketplace-request.json \
        > marketplace-response.json
    JOB_ID=$(jq -er '.jobId' marketplace-response.json)
    JOB_RESULT=$(jq -er '.jobResult' marketplace-response.json)
    # Allow Microsoft to perform initial configuration validation.
    for attempt in {1..6}; do
        case "$JOB_RESULT" in
            succeeded)
                log "Marketplace configuration job succeeded"
                break
                ;;
            pending)
                log "Marketplace configuration pending ($attempt/6)"
                sleep 5
                api_get "configure/${JOB_ID}/status" \
                    > marketplace-response.json
                JOB_RESULT=$(jq -er '.jobResult' \
                    marketplace-response.json)
                ;;
            *)
                log "ERROR: Marketplace configuration job failed"
                jq . marketplace-response.json
                exit 1
                ;;
        esac
    done
    case "$JOB_RESULT" in
        succeeded)
            log "Marketplace configuration validated"
            ;;
        pending)
            log "Marketplace job remains pending; scheduled promotion will continue polling"
            ;;
        *)
            log "ERROR: Marketplace configuration job failed"
            jq . marketplace-response.json
            exit 1
            ;;
    esac
    # Persist the exact submission information for later polling.
    jq -n \
        --arg job "$JOB_ID" \
        --arg tag "$CHART_VERSION" \
        --arg digest "$CNAB_DIGEST" \
        --arg product "$PRODUCT" \
        --argjson names "$PLAN_EXTERNAL_IDS" \
        --arg registry "$ACR_REGISTRY_NAME" \
        --arg repo "$MARKETPLACE_CNAB_REPOSITORY" \
        --slurpfile plans updated-plans.json \
        --argjson sources "$SOURCES" '
        {
            jobId: $job,
            version: $tag,
            digest: $digest,
            product: $product,
            plans: ($plans[0] | map(.plan)),
            planExternalIds: $names,
            registry: $registry,
            repository: $repo,
            sources: $sources
        }
    ' > marketplace-submission.json
    log "Marketplace submission accepted"
    log "Version: $CHART_VERSION"
    log "Job ID: $JOB_ID"
    log "Awaiting Microsoft certification"
}

promote() {
    log "Retrieving latest completed Marketplace submission workflow"
    RUN_INFO=$(gh run list \
        --repo "$GITHUB_REPOSITORY" \
        --workflow release-azure-marketplace.yml \
        --event workflow_run \
        --status completed \
        --limit 1 \
        --json databaseId,conclusion \
        --jq '.[0] // empty')
    if [[ -z "$RUN_INFO" ]]; then
        log "No previous Marketplace submission found"
        return 0
    fi
    RUN_ID=$(jq -er '.databaseId' <<< "$RUN_INFO")
    RUN_CONCLUSION=$(jq -er '.conclusion' <<< "$RUN_INFO")
    if [[ "$RUN_CONCLUSION" != "success" ]]; then
        log "Latest Marketplace submission workflow was unsuccessful"
        log "Refusing to promote an older submission"
        return 0
    fi
    gh run download "$RUN_ID" \
        --repo "$GITHUB_REPOSITORY" \
        --name marketplace-submission
    # Do not auto-promote legacy single-plan artifacts or a different offer/plan set.
    if ! jq -e \
        --arg product "$PRODUCT" \
        --argjson names "$PLAN_EXTERNAL_IDS" '
        .product == $product and .planExternalIds == $names and
        (.plans | type == "array" and length == ($names | length) and
            all(.[]; type == "string" and startswith("plan/")) and
            (length == (unique | length))) and
        (.registry | type == "string" and length > 0) and
        (.repository | type == "string" and length > 0)
    ' marketplace-submission.json >/dev/null; then
        log "Submission is legacy or does not match the configured plans; refusing auto-promotion"
        return 0
    fi
    PLAN_IDS=$(jq -ce '.plans' marketplace-submission.json)
    SUBMITTED_REGISTRY=$(jq -er '.registry' marketplace-submission.json)
    SUBMITTED_REPO=$(jq -er '.repository' marketplace-submission.json)
    JOB_ID=$(jq -er '.jobId' marketplace-submission.json)
    CHART_VERSION=$(jq -er '.version' marketplace-submission.json)
    CNAB_DIGEST=$(jq -er '.digest' marketplace-submission.json)
    log "Checking Marketplace job: $JOB_ID"
    api_get "configure/${JOB_ID}/status" \
        > marketplace-status.json
    JOB_RESULT=$(jq -er '.jobResult' marketplace-status.json)
    case "$JOB_RESULT" in
        pending)
            log "Marketplace certification is still pending"
            return 0
            ;;
        succeeded)
            log "Marketplace configuration job succeeded"
            ;;
        *)
            log "ERROR: Marketplace submission did not succeed"
            jq . marketplace-status.json
            exit 1
            ;;
    esac
    # Retrieve the submission created by this specific job.
    api_get "configure/${JOB_ID}" \
        > marketplace-details.json
    SUBMISSION_ID=$(jq -er \
        --arg product "$PRODUCT" '
        [
            .resources[]
            | select(
                (."$schema" | contains("/submission/")) and
                .product == $product and
                .target.targetType == "preview"
            )
        ]
        | if length == 1 then
            .[0].id
          else
            error("Unable to identify exact preview submission")
          end
    ' marketplace-details.json)
    api_get "submission/${MARKETPLACE_PRODUCT_ID}" \
        > marketplace-submissions.json
    # Do not publish the same submission twice.
    if jq -e \
        --arg id "$SUBMISSION_ID" '
        any(.value[];
            .id == $id and
            .target.targetType == "live"
        )
    ' marketplace-submissions.json >/dev/null; then
        log "Submission is already live or has been submitted to live"
        return 0
    fi
    # Confirm that the exact preview submission is ready.
    if ! jq -e \
        --arg id "$SUBMISSION_ID" '
        any(.value[];
            .id == $id and
            .target.targetType == "preview" and
            .status == "completed" and
            .result == "succeeded"
        )
    ' marketplace-submissions.json >/dev/null; then
        log "Expected preview submission is not ready"
        return 0
    fi
    # Independently verify the CNAB version and digest in preview.
    curl --fail-with-body --silent --show-error \
        -H "Authorization: Bearer $TOKEN" \
        "$API/resource-tree/${PRODUCT}?targetType=preview&\$version=$VERSION" \
        > marketplace-preview.json
    jq -e \
        --argjson plans "$PLAN_IDS" \
        --arg product "$PRODUCT" \
        --arg tag "$CHART_VERSION" \
        --arg digest "$CNAB_DIGEST" \
        --arg registry "$SUBMITTED_REGISTRY" \
        --arg repo "$SUBMITTED_REPO" '
        .resources as $resources
        | all($plans[]; . as $plan
            | [ $resources[] | select(
                (."$schema" | contains("/container-plan-technical-configuration/")) and
                .product == $product and .plan == $plan
              ) ] as $configs
            | if ($configs | length) != 1 then
                error("Missing or ambiguous preview plan: " + $plan)
              elif any($configs[0].cnabReferences[];
                .registryName == $registry and .repositoryName == $repo and
                .tag == $tag and .digest == $digest
              ) then true
              else error("Expected CNAB not found in preview plan: " + $plan)
              end
          )
    ' marketplace-preview.json >/dev/null || {
        log "ERROR: Preview verification failed; refusing live publication"
        return 1
    }
    log "Verified expected CNAB version and digest for every submitted plan"
    SOURCES=$(jq -c '.sources' marketplace-submission.json)
    jq -n \
        --arg schema "$SCHEMA" \
        --arg version "$VERSION" \
        --arg product "$PRODUCT" \
        --arg id "$SUBMISSION_ID" \
        --argjson sources "$SOURCES" '
        {
            "$schema": (
                $schema + "/configure/" + $version
            ),
            resources: [
                {
                    "$schema": (
                        $schema + "/submission/" + $version
                    ),
                    id: $id,
                    product: $product,
                    target: {
                        targetType: "live"
                    },
                    sources: $sources
                }
            ]
        }
    ' > marketplace-live-request.json
    log "Promoting version $CHART_VERSION to live"
    api_post configure marketplace-live-request.json \
        > marketplace-live-response.json
    jq . marketplace-live-response.json
    jq -e '
        .jobId != null and .jobResult != "failed"
    ' marketplace-live-response.json >/dev/null
    log "Live publication request accepted"
}

authenticate

case "${1:-}" in
    submit)
        submit
        ;;
    promote)
        promote
        ;;
    *)
        echo "Usage: $0 {submit|promote}"
        exit 1
        ;;
esac