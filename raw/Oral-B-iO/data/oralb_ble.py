#!/usr/bin/env python3
"""Look at an Oral-B iO from the computer.

  python3 -m venv .venv && .venv/bin/pip install bleak
  .venv/bin/python data/oralb_ble.py scan       # decode advertisements, 40 s
  .venv/bin/python data/oralb_ble.py battery    # connect once and read FF05

On macOS allow Bluetooth for the terminal (or VS Code) when asked:
System Settings > Privacy & Security > Bluetooth.
"""
import argparse
import asyncio
import sys
import time

COMPANY = 0x00DC
CHAR_BATTERY = "a0f0ff05-5047-4d53-8208-4f72616c2d42"
STATES = {1: "starting", 2: "idle", 3: "running", 4: "charging", 5: "setup", 8: "menu",
          9: "summary", 10: "summary", 115: "sleeping", 116: "transport"}
MODES = {0: "daily clean", 1: "sensitive", 2: "gum care", 3: "whiten", 4: "intense",
         5: "super sensitive", 6: "tongue clean", 7: "off", 8: "settings", 9: "off",
         11: "smart adapt", 12: "gentle white"}


def decode(d):
    """Decode the 11 manufacturer data bytes of a brush."""
    total = d[10] & 7
    zone = d[8] & 7
    return {"protocol": d[0], "model": d[1], "firmware": d[2],
            "state": STATES.get(d[3], d[3]), "pressure": "high" if d[4] & 0x80 else "ok",
            "time": d[5] * 60 + d[6], "mode": MODES.get(d[7], d[7]),
            "zone": (total or 4) if zone == 7 else zone, "zone_time": d[9], "zones": total}


def decode_battery(d):
    out = {"percent": d[0]}
    if len(d) >= 3:
        out["seconds_left"] = int.from_bytes(d[1:3], "little")
    if len(d) >= 8:
        out["millivolt"] = int.from_bytes(d[3:5], "little")
        out["milliampere"] = int.from_bytes(d[5:7], "little", signed=True)
        out["celsius"] = int.from_bytes(d[7:8], "little", signed=True)
    return out


def check_permission():
    if sys.platform != "darwin":
        return
    from CoreBluetooth import CBManager
    if CBManager.authorization() in (1, 2):
        sys.exit("Bluetooth is not allowed for this terminal, see --help")


async def start(scanner):
    try:
        await asyncio.wait_for(scanner.start(), 20)
    except asyncio.TimeoutError:
        # leave at once: the Bluetooth backend would block a normal exit
        print("Bluetooth did not start in 20 s, is a permission dialog waiting?", flush=True)
        import os
        os._exit(1)


async def scan(seconds):
    from bleak import BleakScanner
    t0, last, count = time.time(), {}, {}

    def found(device, adv):
        d = adv.manufacturer_data.get(COMPANY)
        if d is None:
            return
        count[device.address] = count.get(device.address, 0) + 1
        if last.get(device.address) == d:
            return
        last[device.address] = d
        info = decode(d) if len(d) == 11 else "not a brush (charger?)"
        print(f"{time.time() - t0:6.1f} {device.address} {adv.rssi} {d.hex(' ')} {info}", flush=True)

    scanner = BleakScanner(found)
    await start(scanner)
    await asyncio.sleep(seconds)
    await scanner.stop()
    for address, n in count.items():
        print(f"{address}: {n} advertisements in {seconds} s")
    if not count:
        print("No brush found: pick it up to wake it, and close the phone app")


async def battery(seconds):
    from bleak import BleakClient, BleakScanner
    queue = asyncio.Queue()
    scanner = BleakScanner(lambda dev, adv: queue.put_nowait(dev)
                           if len(adv.manufacturer_data.get(COMPANY, b"")) == 11 else None)
    await start(scanner)
    try:
        device = await asyncio.wait_for(queue.get(), seconds)
    except asyncio.TimeoutError:
        sys.exit("No brush found: pick it up to wake it, and close the phone app")
    finally:
        await scanner.stop()
    async with BleakClient(device, timeout=15) as client:
        d = bytes(await client.read_gatt_char(CHAR_BATTERY))
    print(d.hex(" "), decode_battery(d))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("command", choices=("scan", "battery"))
    parser.add_argument("-s", "--seconds", type=int, default=40)
    args = parser.parse_args()
    check_permission()
    asyncio.run(globals()[args.command](args.seconds))
