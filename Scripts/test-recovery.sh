#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build
if grep -RE --include='*.swift' 'SubscriptionService\.(refresh|refreshDue|refreshAll)\(|SubscriptionFetcher\.fetch\(' App; then
    echo "Use SubscriptionUpdates for iOS subscription requests" >&2
    exit 1
fi
swiftc -swift-version 6 -strict-concurrency=complete -warnings-as-errors \
    -module-cache-path "$PWD/build/test-module-cache" \
    Shared/AppGroup.swift Shared/TunnelIPC.swift Shared/TunnelProfile.swift Shared/RouteExclusions.swift \
    Shared/RecoveryPlan.swift Shared/RouteTargetPolicy.swift App/StatusPolling.swift \
    App/PrivateClipboard.swift App/ExportRedaction.swift App/LaunchPolicy.swift \
    App/PanelTransport.swift App/PanelPermissions.swift Tests/*.swift -o build/recovery-tests
build/recovery-tests
