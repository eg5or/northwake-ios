# Northwake iOS changelog

## 0.1.4 · 2026-12-27

- Wait for a running engine, matching server and profile revision before saving a connection or live group choice. Keep the requested server separate from the current one. Recheck the settings after an iOS permission prompt.
- End a pending switch when iOS disconnects. Check the original action when a long press completes. Keep active groups and their members safe from stale swipe and edit actions.
- Show a warning when extension status is unavailable. Bound the wait for provider replies. Retry a failed route restoration once. Allow a fresh manual connection after two failures.
- Use a generic server label for newly saved system profiles. Extend diagnostic filtering to cover nested fields, headers and paths. Review any log before sharing.
- Add an offline test suite for the controller, packet tunnel extension and subscription updates. Include it in the manual build workflow.

## 0.1.3 · 2026-12-27

- Wait for a physical interface after wake and invalidate delayed recovery across path changes, manual switches and disconnects.
- Stage a single tunnel configuration with its own revision. Confirm a switch only after the extension accepts that revision, applies any changed routes and starts Xray. Attempt to recover the last confirmed settings after a failed switch.
- Limit IPv4 host exclusions to referenced exits. Allow explicit destination IP rules to take priority over a broader LAN bypass. Indicate the limitations of ping results under VPN.
- Add a hold gesture to cancel connection setup. Clean generated tunnel files after successful removal of the system profile.
- Cancel in-progress subscription updates per source. Scope redirect decisions to one operation. Handle IPv6 literals, internationalized hosts and explicit ports consistently. Drop custom identity headers on plain HTTP and remove private URLs from network errors.

## 0.1.2 · 2026-12-27

- Added per-subscription approval for redirects to a new HTTPS origin, with revocation, limits on redirects and a 16 MiB parser input limit. Only HTTPS support and provider pages without embedded user credentials can open from the subscription menu.
- Reduced duplicate launch and foreground refresh work. A manual action cancels a delayed automatic connection. Active groups are checked before removing a source.
- Preserved the selected member of a manual group when possible. Reject a replacement configuration if an explicit routing or DNS destination in use has disappeared.
- Added a diagnostics preview and filtered log exports. Filters are best effort. Raw logs can contain private information.
- Added Swift 6 tests using synthetic sources, isolated preferences and a scripted transport.

## 0.1.1 · 2026-12-27

- The log viewer shares the connection’s status requests. Delayed poll replies are discarded after clearing the log, changing servers or disconnecting.
- Northwake’s Copy buttons now use a device-local pasteboard item with a one-minute expiry.
- Added deterministic tests for both changes to `Scripts/test-recovery.sh`.

## 0.1.0 · 2026-12-27

- Forked Veil for iOS 1.11.0 for iPhone and iPad. Retained the AGPL license and the pinned model and protocol implementation.
- Isolated the Northwake app, packet tunnel provider and shared container.
- Added first-run subscription onboarding and English/Russian connection recovery feedback.
- Coalesced network changes and deferred wake recovery until a usable path arrives. Added regression tests and build product checks.

## Upstream history

All notable changes to Veil for iOS are recorded here. Releases before the
split are in the [veil-macos changelog](https://github.com/The-Veil-Foundation/veil-macos/blob/main/CHANGELOG.md).

## [Unreleased]

- The iOS app moved out of veil-macos into its own repository, with its
  history. Shared code now comes from the `macos` submodule.
- The README was rewritten with a logo, badges, links to the macOS and
  Android apps, and collapsible sections for the internals.
