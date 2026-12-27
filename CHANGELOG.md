# Northwake iOS changelog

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
