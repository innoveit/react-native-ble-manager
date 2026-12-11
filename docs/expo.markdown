---
layout: page
title: Expo
permalink: /expo/
nav_order: 4
---

# Expo

You can use the library in Expo via a [development build](https://docs.expo.dev/develop/development-builds/introduction/).

React Native BLE Manager 14.x requires React Native's New Architecture. Enable it in your Expo project if your SDK does not enable it by default.

---

Add the config plugin to `app.json`.

```json
{
  "expo": {
    "plugins": [
      [
        "react-native-ble-manager",
        {
          "bluetoothAlwaysPermission": "Allow $(PRODUCT_NAME) to connect to Bluetooth devices"
        }
      ]
    ]
  }
}
```

After adding or changing the plugin configuration, regenerate any existing native projects with [Expo Prebuild](https://docs.expo.dev/workflow/continuous-native-generation/) and rebuild your development build.

**Options**

| Platform| Name| Type | Default | Description |
| --- | --- | --- | --- | --- |
| Android | `neverForLocation` | `Boolean` | `false` | The BLE is not used for location |
| Android | `companionDeviceEnabled` | `Boolean` | `false` | You are using the companion device |
| Android | `isBleRequired` | `Boolean` | `false` | The app require the BLE to work |
| iOS | `bluetoothAlwaysPermission` | `string` or `false` | `'Allow $(PRODUCT_NAME) to connect to bluetooth devices'` | The Bluetooth usage message. Set to `false` to skip setting it in the plugin. |

