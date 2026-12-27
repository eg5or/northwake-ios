#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build
swiftc -swift-version 6 -module-cache-path "$PWD/build/test-module-cache" \
    Shared/RecoveryPlan.swift App/StatusPolling.swift App/PrivateClipboard.swift \
    Tests/main.swift -o build/recovery-tests
build/recovery-tests
