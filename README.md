<p align="center"><img src=".github/assets/logo.png" width="100" alt="Northwake"></p>

# Northwake for iPhone and iPad

A native SwiftUI VPN client for iOS and iPadOS 17+. Northwake runs [Xray-core](https://github.com/XTLS/Xray-core) inside an Apple packet tunnel extension. Bring your own provider. The project includes no accounts, VPN servers, access keys or subscriptions.

[Northwake for Mac](https://github.com/eg5or/northwake-macos) · [Android and Android TV](https://github.com/eg5or/northwake-android) · [Upstream Veil for iOS](https://github.com/The-Veil-Foundation/veil-ios) · [AGPL-3.0](LICENSE)

<p align="center">
  <img src=".github/assets/welcome-en.png" width="270" alt="Northwake on iOS 26.4 Simulator in dark mode">
  <img src=".github/assets/welcome-ru.png" width="270" alt="Northwake in Russian on iOS 26.4 Simulator in light mode">
</p>

## Start with a subscription

1. Tap **Add subscription**. Paste your provider's complete subscription URL, scan its QR code or choose an image. A single server link imports one server.
2. Select a supported node and hold the shield to connect. Allow the iOS VPN profile when prompted.
3. Pull down to refresh subscriptions. Open **Routing** to configure split tunneling or **Settings** to review DNS, server lists and your provider's device ID policy.

The Xray engine supports VLESS including WebSocket and XHTTP, VMess, Trojan and Shadowsocks. Profiles using Hysteria2, TUIC or AnyTLS cannot run on this iOS engine. Provider formats and account limits vary. Treat QR images, logs and profile links as private.

## What changes in Northwake

- Startup skips the unnecessary core restart triggered by the first satisfied path callback.
- The extension tracks Wi-Fi, Ethernet and cellular path changes. It cancels pending recovery on link loss, sleep, manual server switch or disconnect. A wake with no usable path waits for the network to return. Repeated events for an unchanged link do not repeatedly restart Xray.
- The connection card shows the last recovery time and cause. A stopped engine has a retry action. A successful engine restart reports local state only. It cannot certify reachability of a remote site.
- Northwake has its own app and extension identifiers, App Group and VPN profile. It uses iOS app-scoped Keychain access. Existing Veil credentials do not migrate automatically.
- The onboarding and recovery UI follow English and Russian. Shared routing, import and subscription code comes from the pinned upstream submodule.

## Build and test

This is an early developer release. Release builds for iOS Simulator and unsigned iPhoneOS were compiled with Xcode 26.4. The screenshots are from an iPhone 17 Simulator on iOS 26.4. A simulator can show the UI but cannot establish a system VPN. An unsigned device build cannot be installed on a phone. Network handover and live tunnels still require validation on provisioned hardware.

Use a Mac with Xcode 26, the iOS SDK and Go 1.26. The dependency build uses the Go module checksums and installs gomobile and gobind if needed. The generated XCFramework stays outside Git.

```sh
git clone --recurse-submodules https://github.com/eg5or/northwake-ios.git
cd northwake-ios
Scripts/test-recovery.sh
Scripts/build-xraycore.sh
Scripts/build-app.sh simulator Release
Scripts/build-app.sh device Release
Scripts/check-products.sh
```

Open `Northwake.xcodeproj` and select the Northwake scheme. The repository also has a manual GitHub Actions workflow for building both configurations. Simulator and device outputs are in `build/Build/Products/`.

### Signing for an iPhone or iPad

Use an Apple Developer team with Network Extensions and App Groups. Select the same team in **Signing & Capabilities** on both targets. If you need unique identifiers for your own team, update the project, both entitlement files and `Shared/AppGroup.swift` together.

| Item | Identifier |
|---|---|
| Application | `io.github.eg5or.northwake.ios` |
| Packet tunnel | `io.github.eg5or.northwake.ios.tunnel` |
| Shared container | `group.io.github.eg5or.northwake.ios` |
| Network Extension entitlement | `packet-tunnel-provider` |

Install on a registered device from Xcode. Test cold launch, Wi-Fi to cellular, sleep without a network followed by reconnection, manual switch and deliberate disconnect. Verify the app does not bring back a manually disconnected tunnel.

## Source and licenses

Northwake is an independent modified fork of [Veil for iOS](https://github.com/The-Veil-Foundation/veil-ios/tree/b37b2d6ce43b4ff86539765054e7b9e1e408d55d) under the [GNU Affero General Public License v3](LICENSE). Upstream copyright and license notices remain in effect. See [the changes](CHANGELOG.md). The shared desktop sources are pinned to [1bf85a0](https://github.com/The-Veil-Foundation/veil-macos/tree/1bf85a059db39e05bf5e8d9f4cd9e2d4842e84c4). [Xray-core](https://github.com/XTLS/Xray-core) and other dependencies remain under their respective licenses. The dependency versions are in [go.mod](XrayBridge/go.mod).
