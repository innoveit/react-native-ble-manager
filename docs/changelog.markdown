---
layout: page
title: Changelog
permalink: /changelog/
nav_order: 100
---

# Changelog

To read all the details go to the [Github Releases section](https://github.com/innoveit/react-native-ble-manager/releases).

## Release v14.1.0

- **iOS:** Pass `{ onlyNotConnectedLocally: true }` to `getConnectedPeripherals(serviceUUIDs, options)` with a non-empty list of service UUIDs to find system-connected peripherals that still need an app connection. See [#1468](https://github.com/innoveit/react-native-ble-manager/pull/1468).

## Release v14.0.0

- **Breaking change (Android and iOS):** `isPeripheralConnected(peripheralId)` now checks the connection held by BleManager. It returns `false` for unknown peripherals and for peripherals connected only by another app. Remove the `serviceUUIDs` argument when checking your app's connection. To query system-connected peripherals, pass a non-empty list of service UUIDs to `getConnectedPeripherals(serviceUUIDs)` on iOS, or call `getConnectedPeripherals()` on Android. See [#1470](https://github.com/innoveit/react-native-ble-manager/pull/1470).
- **Android:** The library now reads `compileSdkVersion` and `targetSdkVersion` from the root Gradle project, with `compileSdk` and `targetSdk` as fallbacks. This fixes release builds with the React Native 0.89 Android template. See [#1471](https://github.com/innoveit/react-native-ble-manager/pull/1471).

## Release v13.0.x

- **Breaking change in 13.0.0 (Android)** — `advertising.manufacturerRawData` now starts with a 2-byte little-endian company ID, followed by the manufacturer payload. If you parse the `bytes` field or decode the Base64 `data` field, read the company ID as little-endian and start reading the payload at offset 2 instead of 4. Payloads for the same company ID can now include data from both the advertising packet and the scan response. See [13.0.0](https://github.com/innoveit/react-native-ble-manager/releases/tag/v.13.0.0).
- **iOS in 13.0.0** — Added Swift Package Manager support. See [#1455](https://github.com/innoveit/react-native-ble-manager/pull/1455).
- **Android in 13.0.1 and 13.0.2** — Reduced lock contention when listing discovered peripherals, rolled back `start()` when receiver registration fails, and kept the command queue moving after write errors. See [13.0.1](https://github.com/innoveit/react-native-ble-manager/releases/tag/v.13.0.1) and [13.0.2](https://github.com/innoveit/react-native-ble-manager/releases/tag/v.13.0.2).
- **iOS in 13.0.3** — Scans without a service filter when no service UUIDs are supplied. See [13.0.3](https://github.com/innoveit/react-native-ble-manager/releases/tag/v.13.0.3).

## Release v12.6.x

- **iOS** — Fixed service discovery for peripherals with multiple instances of a service, reported stale GATT caches through `retrieveServices` errors, and fixed race conditions in peripheral and write callback handling. See [12.6.0](https://github.com/innoveit/react-native-ble-manager/releases/tag/v.12.6.0) and [12.6.1](https://github.com/innoveit/react-native-ble-manager/releases/tag/v.12.6.1).
- Made `start()` idempotent and added `forceReinitialize` and `logLevel` options. Also fixed scan handling when Bluetooth is disabled on Android and when a new scan replaces a timed scan on iOS. See [12.6.1](https://github.com/innoveit/react-native-ble-manager/releases/tag/v.12.6.1).

## Release v12.5.x

- **iOS** — Preserved the native error code, domain, and message in structured callback errors. See [12.5.0](https://github.com/innoveit/react-native-ble-manager/releases/tag/v.12.5.0).
- **Android** — Fixed compatibility with Android Gradle Plugin 9's built-in Kotlin support and forwarded the GATT status on remote disconnect. See [12.5.2](https://github.com/innoveit/react-native-ble-manager/releases/tag/v.12.5.2) and [12.5.3](https://github.com/innoveit/react-native-ble-manager/releases/tag/v.12.5.3).

## Release v12.4.x
- **BREAKING CHANGE** - Refactor `scan` method.
- Added `isStarted` method.

## Release v12.3.x

- [Android only] Added `useScanIntent` scan option to receive results via `PendingIntent` on API 26+.

## Release v12.2.x

- [iOS only] Feature start notification with buffer.

## Release v12.1.X

- Added expo plugin.


## Release v12.0.X

- Added support for React Native 0.76 new architecture.

## Release v11.5.X

- [Android only] Implement companion device manager support.

## Release v11.4.X

- Add support for Android 14.

## Release v11.3.X

- [Android only] Added scan filter for manufacturer data.

## Release v11.2.X

- Added `isScanning` method.

## Release v11.1.X

- Added `writeDescriptor` method.

## Release v11.0.X

- The iOS module has been completely rewritten in Swift.
- The manufacturerData field has been made consistent between Android and iOS.
