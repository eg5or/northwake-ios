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

## Switching and recovery

In [preview 0.1.4](https://github.com/eg5or/northwake-ios/releases/tag/v0.1.4), tapping a row while disconnected still selects it immediately. When you choose **Connect**, switch servers while online or change the member of an active manual group, Northwake waits for the extension to report a running engine with the requested server ID and profile revision before saving that choice. A changed subscription or settings snapshot can prevent the choice from being saved. Check the current server and try again.

The shield turns orange if the extension stops answering or cannot confirm the running configuration. A green shield indicates a running engine with matching network settings. It cannot verify internet access or the physical location of an exit. iOS Settings uses the generic server label **Northwake** for profiles saved by this version.

The app stages the Xray configuration, DNS and route settings together in the shared app container. The extension publishes the profile after applying the network settings and starting the engine. If a replacement fails, it tries to restore the previous settings and engine. If restoring the routes fails, the extension retries once after half a second. If both attempts fail, choose a working server manually. Traffic can be interrupted.

Hold the shield to cancel a connection in progress. A prompt from iOS may still finish saving a system profile. To remove the profile, disconnect first and open **Settings → VPN profile**. After iOS confirms removal, Northwake removes the generated tunnel files and local engine log. The list of subscriptions and imported servers remains in the app.

The system can route traffic to excluded destinations outside the tunnel, including traffic from other apps. The client now selects up to 256 IPv4 host exclusions from the active exit, its pool and active routing or DNS targets. It does not resolve hostnames to build the list. With LAN bypass enabled, explicit IP and CIDR rules can bring overlapping private ranges back into Xray for evaluation. This does not cover every domain or GeoIP match. For sensitive destinations, verify the result on a test device. Latency checks of other nodes can be misleading while connected.

## Subscription redirects

Starting with [0.1.2](https://github.com/eg5or/northwake-ios/releases/tag/v0.1.2), an update stops before sending a subscription link to a new HTTPS host or port. Check the destination with your provider. The new host could receive the key embedded in your URL. A redirect to a different path on the same origin can proceed without a prompt.

- For an import, review the addresses on the Add screen. For an existing source, open the warning next to the subscription. If you leave it pending, the previous server list stays available.
- Approval applies to this subscription and URL, including future refreshes. To remove it, open **Sources** or the subscription menu under **Advanced → Source and redirects**, then select **Revoke permissions**.
- A change of origin drops device headers and your custom user agent for the rest of the chain. Northwake refuses HTTPS downgrades and stops after five redirects. Use an HTTPS source. A manually entered HTTP link can expose its key on the very first request. The client omits device headers and custom User-Agent on HTTP.
- Stop an in-progress update from its source. Cancellation is scoped to the current request. It prevents later redirects and applying a stale list. It cannot retract a request already sent.
- The app records approved destinations and a digest of the original link in local preferences. A URL may still be stored by the subscription manager. Protect device backups and use test credentials.

## Server selection after updates

A delayed launch connection is cancelled if you disconnect manually or if the selected node is no longer available. Northwake attempts to keep the selected member of a manual group. If the member disappears, select another server before reconnecting. Automatic groups can still choose among available members. This relies on the provider entries being matched correctly across updates. It cannot verify the physical location of an exit.

If a routing rule or DNS resolver in use points to an unavailable exit, Northwake rejects the new configuration before writing it. Check the affected rule or DNS settings, choose an available destination and apply the changes again.

### Смена сервера и восстановление

В версии 0.1.4 касание строки при отключённом VPN сразу сохраняет выбор. При подключении через меню, смене сервера или выборе участника активной группы с ручным выбором клиент ждёт, пока расширение подтвердит запуск ядра, сервер и версию профиля. Если за это время изменились подписка или настройки, проверьте текущий сервер и повторите выбор.

Если расширение перестало отвечать, щит станет оранжевым. Зелёный щит означает, что расширение подтвердило работу ядра и соответствие сетевых параметров. Доступ в интернет проверьте отдельно. После неудачного переключения расширение пытается вернуть предыдущие настройки. Если маршруты восстановить не удалось, оно повторит попытку через полсекунды. При повторном сбое выберите рабочий сервер вручную.

При выходе из сна клиент ждёт доступного сетевого интерфейса. Для отмены подключения удерживайте щит. Ручное отключение отменяет отложенный перезапуск. Запрос iOS на сохранение профиля может завершиться отдельно.

Для исключений из VPN клиент берёт до 256 адресов IPv4 из используемых выходов, в том числе из правил и настроек DNS. Исключения действуют на все приложения устройства. Результаты замера задержки других серверов при включённом VPN могут быть неточными. Правила с адресом или подсетью локальной сети могут передать соответствующий диапазон в Xray даже при включённом обходе LAN. Проверяйте маршруты на реальном устройстве.

В настройках можно удалить системный профиль после отключения VPN. После подтверждения от iOS клиент удаляет сгенерированные файлы туннеля и журнал ядра. Подписки и импортированные серверы остаются в приложении.

### Обновление подписки на iPhone и iPad

С версии 0.1.2 перед переходом на другой адрес HTTPS или порт Northwake покажет оба адреса. Уточните у провайдера, кому принадлежит новый адрес. Он может получить ключ из ссылки подписки. При первой загрузке подтвердить переход можно прямо на экране добавления. При обновлении нажмите на предупреждение у подписки. Если оставить запрос без ответа, старый список серверов сохранится.

Разрешение действует и при следующих обновлениях этой подписки. Чтобы его отозвать, откройте «Источники» или пункт «Источник и переходы» в расширенном меню подписки. Нажмите «Отозвать разрешения». Для первого запроса используйте HTTPS. Ссылка HTTP может раскрыть ключ до первого перенаправления. При HTTP клиент опускает HWID, заголовки устройства и пользовательский User-Agent.

В «Источниках» можно отменить текущее обновление одной подписки. Клиент остановит дальнейшие переходы по ссылкам и сохранит предыдущий список серверов. Уже отправленный запрос отозвать нельзя.

Когда выбранный сервер пропадает из ручной группы, подключение при запуске отменяется. Выберите доступный узел. Если недоступный сервер указан в действующем правиле или в настройках DNS, сначала исправьте их. Автоматические группы по-прежнему могут менять сервер.

## Clipboard and live logs

Northwake’s **Copy** buttons put subscription links, server details, device IDs, logs and diagnostics on this device’s clipboard with a one-minute expiry. iOS handles expiration, so a newer item copied elsewhere is left alone. Text selection, QR codes and the system Share sheet are separate ways to export data. Anyone with a subscription link may be able to use it.

Log Copy and Share apply a filter to common credentials, addresses and identifiers. The diagnostics preview uses a limited set of fields. Raw logs remain visible locally. Filters can miss unusual values. Review exports before posting them.

Opening the log adds its latest lines to the existing status request. Only one polling loop runs per connection. Closing the log stops requesting its contents. Late replies cannot restore cleared log lines.

### Буфер обмена и журнал

Кнопки **«Копировать»** в Northwake помещают ссылки подписок, данные серверов, идентификатор устройства, журнал и диагностику в локальный буфер на одну минуту. Сроком действия управляет iOS. Если после этого скопировать другой текст, он останется в буфере. Ограничение относится только к кнопкам Northwake. Выделение текста, QR-коды и системное меню «Поделиться» работают отдельно. Ссылка подписки может давать доступ к аккаунту.

При копировании журнала или отправке через «Поделиться» приложение скрывает распространённые форматы ключей, адресов и идентификаторов. В самом приложении журнал остаётся видимым. Фильтр может пропустить нестандартный секрет. Перед отправкой проверьте текст и предварительный просмотр диагностики.

Когда журнал открыт, приложение запрашивает последние строки вместе со статусом соединения. Частота запросов остаётся прежней. После закрытия журнала приложение перестаёт запрашивать его содержимое. Ответ, пришедший после очистки журнала, не вернёт старые строки.

## Build and test

This is an early developer release. Release builds for iOS Simulator and unsigned iPhoneOS were compiled with Xcode 26.4. The screenshots are from an iPhone 17 Simulator on iOS 26.4. A simulator can show the UI but cannot establish a system VPN. An unsigned device build cannot be installed on a phone. Network handover and live tunnels still require validation on provisioned hardware.

Use a Mac with Xcode 26, the iOS SDK and Go 1.26. The dependency build uses the Go module checksums and installs gomobile and gobind if needed. The generated XCFramework stays outside Git.

```sh
git clone --recurse-submodules https://github.com/eg5or/northwake-ios.git
cd northwake-ios
Scripts/test-recovery.sh
Scripts/test-offline.sh
Scripts/build-xraycore.sh
Scripts/build-app.sh simulator Release
Scripts/build-app.sh device Release
Scripts/check-products.sh
```

`Scripts/test-recovery.sh` exercises network recovery, atomic profile replacement, obsolete and cancelled operations, polling, startup selection, route exclusions, DNS checks, consent, redirect handling, clipboard expiry and export filtering with synthetic data. It requires Swift 6 and runs without a VPN profile, device, signing credentials or access to the real clipboard.

`Scripts/test-offline.sh` compiles the app controller, packet tunnel provider and subscription updater in separate macOS processes. It replaces system services, the network and Xray with test doubles. Swift 6 and Python 3 are required. The tests use temporary files and synthetic profiles. They do not measure throughput or establish a VPN.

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
