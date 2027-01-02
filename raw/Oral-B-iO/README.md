# Oral-B iO display

Tasmota extension (Berry + LVGL) that shows the brushing timer and the four zones of an
Oral-B iO toothbrush.

It runs in the background and covers the screen only while the brush is in use. It draws
on the LVGL system layer, so another application keeps running below and needs no changes.

| On screen | Source |
| --- | --- |
| Before brushing: mode, state and battery | brush |
| Timer: red = pressure too high, green = correct, white = low | brush |
| Ring with the four zones, filled blue as they are done | brush |
| After brushing: time with correct (green) and high (red) pressure, also with low (white) when it is more than high, battery | session summary of the brush, until then measured by the app |

The app shows up when: the brush is taken from the charger; put on it; wakes up; opens
its menu; changes the mode; a button is pressed; and hides after 15 seconds without
activity, or after 90 seconds in the same menu. After brushing the result stays for 45
seconds. The brush also advertises with its display off, so the app reacts to changes
and not to the state alone. When the mode is changed while the timer is shown, it
replaces the timer for 3 seconds.

The app finds the brush by its Bluetooth advertisements, connects when the brush is in use
and disconnects when the screen hides or the summary is read. Connected, the brush reports
every change at once, also the pressure and the battery. About 3 seconds after brushing
the app reads the summary. It tries again when the brush has not stored the session yet,
and the last of 4 attempts reads only the battery. Until the summary is there, or without
it, the times measured by the app are shown. The brush often does not provide the new
session in time (seen with 1 and 2 minutes), then the measured times stay. They can differ
a little from the display of the brush: the pressure is unknown until the app is
connected, and these seconds count as correct. With more than 10 of them only the time
with high pressure is shown. Brushes with a protocol older than version 7 have no usable
summary, so only the battery is read.

If the connection fails, the app goes on with the advertisements. Then updates can be late,
there is no battery and no summary, and the newer brush (protocol version 9) shows only too high
pressure.

The brush accepts one connection: **while the app uses it, the phone app and an iO Sense
charger cannot connect.**

Without `oralb_mac` this is so for every brush nearby.

**Zones are time based.** They follow the pacer of the brush, not the position in the
mouth. The brush does not report a position, the Oral-B app computes it from motion data
with its own model. The brush reports which zone is active and when all are done, but
not how long a zone takes. The app starts with 30 seconds, learns the time after the
first zone and adjusts it with every other one.

## Setup

1. Build and flash Tasmota with BLE and LVGL: [docs/tasmota-build.md](docs/tasmota-build.md)
2. Configure the display (`display.ini`).
3. Upload the app: `./upload.sh <hostname>`. It uses `TASMOTA_DEVICE` and
   `TASMOTA_INSTALL_DIR` if set, and restarts the device.

All settings are optional. Set them in the Berry console and restart:

```berry
import persist
persist.oralb_mac = "A0B1C2D3E4F5"
persist.save()
```

| Setting | Used for | Default |
| --- | --- | --- |
| `persist.oralb_mac` | address of your brush, to use only this one | any brush nearby |
| `persist.oralb_clock_font` | timer | `seg7-48` |
| `persist.oralb_text_font` | mode, state and result | `montserrat-20` |

Take the address from the log (`ORB: brush A0B1C2D3E4F5`) and write it the same way, in
capital letters and without colons. Other brushes are then ignored and can be used with the
phone app. The radio also delivers only the packets of this brush, so the display misses
fewer updates. With the BLE driver of Tasmota its Bluetooth sensors are then not received
any more.

A font is a TTF file (`verdana.ttf-18`) or an embedded font (`montserrat-20`).

## With the BLE driver of Tasmota

The firmware uses the small BLE library of this project, added with one line. The app also
runs with the BLE driver of Tasmota (`USE_MI_ESP32`), but that driver cannot stay connected to
the brush. The app then uses only the advertisements:

| | `lib/berry_ble` | Tasmota driver |
| --- | --- | --- |
| Mode, state, timer and zones | yes | yes, updates can be late |
| Too high pressure (red) | yes | yes |
| Correct pressure (green) | yes | not with the newer brush (protocol 9) |
| Battery | yes | no |
| Result after brushing | session summary of the brush, or measured | only measured, with the newer brush only the time with high pressure |
| `SetOption115 1` | not needed | needed |

The log then shows `ORB: brush disconnected, reason 534`, `ORB: cannot connect the brush` and
`ORB: read failed, error 1`. Build flags: [docs/tasmota-build.md](docs/tasmota-build.md).

## Files

- `src/` the app
- `lib/berry_ble/` the Berry module `BLE`, built into the firmware
- `data/oralb_ble.py` decodes the brush on the computer: `scan` and `battery`
- `data/screen.py` saves the screen of the display as PNG: `python3 data/screen.py <hostname>`
- `docs/` protocol and firmware notes
