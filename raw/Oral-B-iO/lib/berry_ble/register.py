# Adds the module to the Berry module table of Tasmota. Tasmota writes an empty modules.h at
# the start of every build, so nothing stays behind in other environments.
from os.path import join

Import("env")

path = join(env.subst("$PROJECT_DIR"), "lib", "libesp32", "berry_custom", "src", "modules.h")
entry = "&be_native_module(BLE),"
with open(path) as f:
    text = f.read()
if entry not in text:
    if "CUSTOM_NATIVE_MODULES" not in text:
        raise RuntimeError("berry_ble: unexpected content of " + path)
    with open(path, "w") as f:
        f.write(text.replace("CUSTOM_NATIVE_MODULES", "CUSTOM_NATIVE_MODULES " + entry, 1))
