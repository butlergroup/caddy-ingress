#!/usr/bin/env bash
set -euo pipefail

API="https://graph.microsoft.com/rp/product-ingestion"
VERSION="${MARKETPLACE_API_VERSION:-2026-11-01}"
SCHEMA="https://schema.mp.microsoft.com/schema"
PRODUCT="product/${MARKETPLACE_PRODUCT_ID}"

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
    # Retrieve the existing offer configuration.
    api_get "resource-tree/${MARKETPLACE_PRODUCT_ID}" \
        > marketplace-resources.json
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
    # Identify the existing plan technical configuration.
    jq -e \
        --arg plan "$MARKETPLACE_PLAN_ID" '
        [
            .resources[]
            | select(
                (."$schema" |
                    contains("/container-plan-technical-configuration/"))
                and .plan == $plan
            )
        ]
        | if length == 1 then
            .[0]
          else
            error("Unable to identify a unique container plan")
          end
    ' marketplace-resources.json > marketplace-plan.json
    # Reuse the existing ACR configuration.
    CNAB_REFERENCE=$(jq -ce \
        --arg registry "$ACR_REGISTRY_NAME" \
        --arg repo "$MARKETPLACE_CNAB_REPOSITORY" \
        --arg tag "$CHART_VERSION" \
        --arg digest "$CNAB_DIGEST" '
        [
            .cnabReferences[]
            | select(
                .registryName == $registry and
                .repositoryName == $repo
            )
        ]
        | first
        | select(. != null)
        | .tag = $tag
        | .digest = $digest
    ' marketplace-plan.json)
    # Refuse to overwrite a previously referenced version.
    if jq -e \
        --argjson ref "$CNAB_REFERENCE" '
        any(.cnabReferences[];
            .repositoryName == $ref.repositoryName and
            .registryName == $ref.registryName and
            .tag == $ref.tag and
            .digest != $ref.digest
        )
    ' marketplace-plan.json >/dev/null; then
        log "ERROR: CNAB version already exists with a different digest"
        exit 1
    fi
    # Preserve existing CNAB references and add the new one.
    jq \
        --argjson ref "$CNAB_REFERENCE" '
        {
            "$schema": ."$schema",
            id,
            product,
            plan,
            clusterExtensionType,
            cnabReferences: (
                .cnabReferences + [$ref] | unique
            )
        }
    ' marketplace-plan.json > updated-plan.json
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
        --slurpfile plan updated-plan.json '
        {
            "$schema": (
                $schema + "/configure/" + $version
            ),
            resources: [
                $plan[0],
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
            ]
        }
    ' > marketplace-request.json
    log "Submitting offer to Microsoft Marketplace"
    api_post configure marketplace-request.json \
        > marketplace-response.json
    JOB_ID=$(jq -er '.jobId' marketplace-response.json)
    if jq -e '.jobResult == "failed"' \
        marketplace-response.json >/dev/null; then
        jq . marketplace-response.json
        exit 1
    fi
    # Persist the exact submission information for later polling.
    jq -n \
        --arg job "$JOB_ID" \
        --arg tag "$CHART_VERSION" \
        --arg digest "$CNAB_DIGEST" \
        --arg product "$PRODUCT" \
        --arg plan "$MARKETPLACE_PLAN_ID" \
        --argjson sources "$SOURCES" '
        {
            jobId: $job,
            version: $tag,
            digest: $digest,
            product: $product,
            plan: $plan,
            sources: $sources
        }
    ' > marketplace-submission.json
    log "Marketplace submission accepted"
    log "Version: $CHART_VERSION"
    log "Job ID: $JOB_ID"
    log "Awaiting Microsoft certification"
}

promote() {
    log "Retrieving latest successful Marketplace submission"
    RUN_ID=$(gh run list \
        --repo "$GITHUB_REPOSITORY" \
        --workflow release-azure-marketplace.yml \
        --event workflow_run \
        --status success \
        --limit 1 \
        --json databaseId \
        --jq '.[0].databaseId // empty')
    if [[ -z "$RUN_ID" ]]; then
        log "No previous Marketplace submission found"
        return 0
    fi
    gh run download "$RUN_ID" \
        --repo "$GITHUB_REPOSITORY" \
        --name marketplace-submission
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
        "$API/resource-tree/${MARKETPLACE_PRODUCT_ID}?targetType=preview&\$version=$VERSION" \
        > marketplace-preview.json
    jq -e \
        --arg plan "$MARKETPLACE_PLAN_ID" \
        --arg tag "$CHART_VERSION" \
        --arg digest "$CNAB_DIGEST" \
        --arg repo "$MARKETPLACE_CNAB_REPOSITORY" '
        any(.resources[];
            (."$schema" |
                contains("/container-plan-technical-configuration/"))
            and .plan == $plan
            and any(.cnabReferences[];
                .repositoryName == $repo and
                .tag == $tag and
                .digest == $digest
            )
        )
    ' marketplace-preview.json >/dev/null
    log "Verified expected CNAB version and digest"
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