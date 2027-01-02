# Oral-B iO BLE protocol

Short version of what this app needs. Source:
[thomasgregg/oralb-ha](https://github.com/thomasgregg/oralb-ha/blob/main/docs/protocol.md).
The advertisement is checked against our own brush, see below.

## Advertisement

Manufacturer data with company id `0x00DC` (Procter & Gamble), followed by 11 bytes.
The iO Sense charger uses the same id with a different length.

| Byte | Content |
| --- | --- |
| 0 | protocol version |
| 1 | model |
| 2 | firmware |
| 3 | state: 2 idle, 3 running, 4 charging, 8 menu, 9/10 summary, 115 sleeping |
| 4 | flags: `0x80` high pressure, `0x40` normal pressure (see below), `0x08` power button, `0x04` mode button |
| 5, 6 | brushing time: minutes, seconds |
| 7 | mode: 0 daily clean, 1 sensitive, 2 gum care, 3 whiten, 4 intense, 5 super sensitive, 6 tongue clean, 8 settings, 11 smart adapt, 12 gentle white |
| 8 | bits 0-2 zone (0 none, 1-6, 7 = last zone), bits 3-5 display face |
| 9 | seconds in the current zone |
| 10 | bits 0-2 number of zones |

The brush accepts one connection and stops advertising while it is connected. If the
display shows "No signal" while brushing, the phone app or an iO Sense charger probably
holds the connection.

Recorded from our brush (protocol 6, model `0x31`, firmware `0x19`):

- It advertises every 0.3 to 0.6 seconds while in use.
- Taken from the charger it goes directly to state 8 (menu), not to 2 (idle).
- On the charger it sends state 4 with the time reset to 0 for about 30 seconds, then
  nothing until it is picked up.
- The mode can change while brushing, state 3 and the timer continue.
- The zone (byte 8) counts 1, 2, 3, 4 and is 7 when all zones are done.
- Seconds in the zone (byte 9) and number of zones (byte 10) are always 0.

The same with a newer brush (protocol 9, model `0x36`, firmware `0x58`), except:

- After brushing it sends state 10 (summary) with the time for about 36 seconds, then
  state 2 with the time reset to 0.
- Byte 9 is always 1 and does not count, byte 10 is 8 while brushing.
- Changing the mode while brushing can restart the timer at 0 (seen with tongue clean).

The flags while brushing. Only `0x80` is reliable: the newer brush sends the same value
with low and with correct pressure. The difference is only in `FF0B`, which needs a
connection while brushing:

| Brush | Low or correct pressure | Too high |
| --- | --- | --- |
| protocol 6 | `0x70`, `0x72` | `0xB0`, `0xB2` |
| protocol 9 | `0x32` | `0xF2` |

## GATT

Service `A0F0FF00-5047-4D53-8208-4F72616C2D42`, no pairing needed. Characteristics use
the same UUID with another `FFxx`.

| Char | Content |
| --- | --- |
| `FF04` | state |
| `FF05` | battery: percent, seconds left (u16), mV (u16), mA (i16), °C (i8), little endian |
| `FF07` | mode |
| `FF08` | time: minutes, seconds, notifies every second |
| `FF09` | zone (0 based, `F0` none, `FF` last), seconds in zone, number of zones |
| `FF0B` | pressure: 0 low, 1 normal, 2 high |
| `FF29` | summary of the last session, see below |

`FF29` on protocol 7 and 8 has 21 bytes, little endian. On our brush with protocol 9 it
has 23 bytes, the last two were 0:

| Byte | Content |
| --- | --- |
| 0-3 | start, seconds on the clock of the brush |
| 4, 5 | session id (13 bits), user id (3 bits) |
| 6, 7 | target in seconds (13 bits), number of zones (3 bits) |
| 8, 9 | duration in seconds |
| 10, 11 | time with high pressure, 0.1 s |
| 12, 13 | time with low pressure, 0.1 s |
| 14, 15 | average and maximum pressure, 0.1 N |
| 16, 17, 18 | number of high pressure, low pressure and power-on events |
| 19 | mode |
| 20 | battery percent at the end |

While the brush is in use the app subscribes to `FF04`, `FF07`, `FF08`, `FF09` and `FF0B`
and reads `FF05` once. It reads `FF29` after brushing and ignores it when the duration does not match the
timer, because the brush needs some seconds to store the session. After a short test the
brush still returned an older session 30 seconds later. The last attempt therefore reads
`FF05` and shows only the battery, as for other protocol versions.

The duration alone is not enough to detect an older session: most sessions take 2 minutes.
The app therefore also reads `FF29` after connecting and ignores a summary with the same
start and id after brushing. Correct pressure is the duration minus high and low.

Our brush with protocol 9 did not store a session of 1:04, `FF29` still had the older one 20
seconds later. Its display showed 40 s ideal and 17 s low, so 7 s high. The app had measured
35 s ideal, 7 s high and 5 s before it was connected. It therefore counts these seconds as
ideal. This is based on one session only, the log shows the values (`ORB: measured`).

A session of 2:02 was also not in `FF29` 15 seconds after the first read. Connected from the
start, the app had measured 60 s ideal, the display of the brush showed 59 s.

## Tasmota BLE notes

These are about the MI32 driver of Tasmota. Our own module `lib/berry_ble` has the same
functions, but checks the buffer size, queues the advertisements and does not start an MTU
exchange.

- `BLE.adv_cb` needs a buffer of 264 bytes on the ESP32-S3. The Tasmota documentation
  uses `bytes(-64)`, but these builds have extended advertising enabled and the driver
  copies 9 + up to 255 bytes without checking the buffer size.
- The driver has a buffer for one advertisement and drops all others until it is fetched,
  every 50 ms by default. The app calls `BLE.loop()` in the fast loop to miss fewer.
- `BLE.adv_watch` filters by address in the radio. It cannot be removed before a restart.
- The manufacturer index passed to the callback points to the company id, the element
  length is two bytes before it.
- The brush starts the MTU exchange itself. The library (esp-nimble-cpp) then gets `BLE_HS_EALREADY` (2)
  for its own request, treats it as a failed connection and disconnects.
- `BLE.conn_cb(nil, nil)` disconnects, ends the connection task and restarts the scan.
  The result of `BLE.run` is an error number (0 = ok) and the operation. A failed
  connection is reported after about 35 seconds.
