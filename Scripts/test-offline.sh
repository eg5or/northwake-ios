#!/usr/bin/env bash
# Compile the production controller and provider with in-process stand-ins on macOS.
set -euo pipefail
cd "$(dirname "$0")/.."
work="$(mktemp -d "${TMPDIR:-/tmp}/northwake-ios.XXXXXXXX")"
trap 'rm -rf "$work"' EXIT
mkdir -p "$work"/{home,tmp,cache}
export CFFIXED_USER_HOME="$work/home" HOME="$work/home" TMPDIR="$work/tmp/"
shared=(Shared/RecoveryPlan.swift Shared/TunnelIPC.swift Shared/TunnelProfile.swift)
compile() {
    local group="$1"
    shift
    swiftc -swift-version 6 -strict-concurrency=complete -warnings-as-errors \
        -D NORTHWAKE_OFFLINE_TESTS -module-cache-path "$work/cache" \
        "$@" "Tests/Offline/$group"/{Stubs,main}.swift -o "$work/$group"
    python3 -c 'import subprocess,sys; subprocess.run([sys.argv[1]], timeout=45, check=True)' "$work/$group"
}
compile Controller "${shared[@]}" Shared/RouteTargetPolicy.swift App/{LaunchPolicy,StatusPolling,TunnelController}.swift
compile Provider "${shared[@]}" Tunnel/PacketTunnelProvider.swift
compile Subscriptions App/{SubscriptionUpdates,PanelPermissions,PanelTransport}.swift
