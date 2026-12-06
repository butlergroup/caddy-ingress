#!/bin/bash
set -eo pipefail

echo "Updating all dependencies..."

go get -u ./...

echo "Restoring pinned dependencies..."

go get \
    "k8s.io/kube-openapi@v0.0.0-20260821135717-be32def86098" \
    "github.com/quic-go/quic-go@v0.64.1" \
    "github.com/smallstep/certificates@v0.30.3-0.20261105213751-6d5a251fbe01" \
    "github.com/smallstep/cli-utils@v0.13.0" \
    "go.step.sm/crypto@v0.92.1" \
    "github.com/go-jose/go-jose/v4@v4.1.9"

echo "Cleaning graph..."
go mod tidy

echo "Verifying modules..."
go mod verify
