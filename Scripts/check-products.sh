#!/usr/bin/env bash
# Check the actual Xcode products. This does not install or activate a VPN.
set -euo pipefail
cd "$(dirname "$0")/.."
for sdk in iphonesimulator iphoneos; do
    app="build/Build/Products/${1:-Release}-$sdk/Northwake.app"
    provider="$app/PlugIns/NorthwakeTunnel.appex"
    app_id="$(plutil -extract CFBundleIdentifier raw "$app/Info.plist")"
    provider_id="$(plutil -extract CFBundleIdentifier raw "$provider/Info.plist")"
    test "$provider_id" = "$app_id.tunnel"
    test "$(plutil -extract NSExtension.NSExtensionPointIdentifier raw "$provider/Info.plist")" = com.apple.networkextension.packet-tunnel
    grep -Fq "let tunnelBundleIdentifier = \"$provider_id\"" Shared/AppGroup.swift
    grep -Fq "let identifier = \"group.$app_id\"" Shared/AppGroup.swift
    for target in Northwake NorthwakeTunnel; do
        grep -Fq "<string>group.$app_id</string>" "Config/$target.entitlements"
        grep -Fq "<string>packet-tunnel-provider</string>" "Config/$target.entitlements"
    done
    xcrun lipo "$app/Northwake" -verify_arch arm64
    xcrun lipo "$provider/NorthwakeTunnel" -verify_arch arm64
    echo "PASS $sdk • $app_id • $provider_id • arm64"
done
