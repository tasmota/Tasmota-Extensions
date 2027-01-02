# Tasmota firmware with BLE and LVGL

The normal LVGL builds have no BLE, and the Bluetooth builds have no display support, so
a custom environment is needed. BLE comes from `lib/berry_ble` in this project, a small
library with the Berry module `BLE`. Tasmota itself is not changed. Add to
`platformio_tasmota_cenv.ini` in the Tasmota checkout, with the path of this project:

```ini
; ESP32-P4, BLE through the hosted ESP32-C6
[env:tasmota32p4-oralb]
extends                   = env:tasmota32p4
lib_deps                  = symlink:///path/to/Oral-B-iO/lib/berry_ble

; ESP32-S3
[env:tasmota32s3-oralb]
extends                   = env:tasmota32s3-qio_opi-all
lib_deps                  = symlink:///path/to/Oral-B-iO/lib/berry_ble
```

Tasmota has other `qio_opi` environments for the ESP32-S3, use the one that fits your board.

No build flags are needed, the library sets `CONFIG_NIMBLE_CPP_IDF` for itself. Do not add
`USE_MI_ESP32`, `USE_BLE_ESP32` or `FIRMWARE_BLUETOOTH`, the build then stops with an error.
The ESP32-S2 has no Bluetooth. The ESP32-P4 has no radio of its own and needs an ESP32-C6
with ESP-Hosted.

BLE starts when the app is loaded and Wi-Fi or Ethernet is connected, the log shows
`ORB: BLE ready`. `SetOption115` is not used. While BLE runs, the sleep mode of Wi-Fi stays
on, also with `Sleep 0` or `SetOption127 1`, because the radio is shared.

## With the BLE driver of Tasmota

The app also runs with the BLE driver of Tasmota (MI32), which adds the Xiaomi sensors, their
commands and a web page. It cannot stay connected to the brush, so there is no battery and no
summary, and the newer brush shows only too high pressure, see the
[README](../README.md#with-the-ble-driver-of-tasmota). Use these flags instead of `lib_deps`,
here for the ESP32-P4, and `SetOption115 1` in the console:

```ini
build_flags               = ${env:tasmota32p4.build_flags}
                            -DUSE_MI_ESP32
                            -DUSE_MI_EXT_GUI
                            -DCONFIG_NIMBLE_CPP_IDF
```

## Freeze of 5 seconds on the ESP32-P4

Seen with the Wi-Fi coprocessor ESP32-C6, firmware 0.0.6: every `tele/STATE` message and
`Status 11` stop the device for 5 seconds, also the display and BLE. Probably
`esp_wifi_sta_get_negotiated_phymode()` waits for an answer that this firmware does not
give, the Wi-Fi mode is then shown as `low rate`. It happens after the start and every
`TelePeriod` (300 seconds). `TelePeriod 0` turns the messages off.

## Flashing

A device that already runs Tasmota with the same partitions can be updated as usual (OTA).

For a new device, or when the partitions change, flash
`build_output/firmware/<environment>.factory.bin` at address 0 over USB. This replaces the
file system: save `display.ini` and other files first.

The ESP32-P4 build runs on our display. The ESP32-S3 build was not yet run on a device.
