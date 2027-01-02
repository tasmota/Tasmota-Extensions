/*
  Minimal Berry module `BLE` for Tasmota32, used instead of the MI32 driver (USE_MI_ESP32).

  The functions have the same names, arguments and results as in the MI32 driver, but only
  what a BLE client needs is here: no sensors, no web page, no BLE server, no SetOption115.
  The radio starts with the first `import BLE`.

  BLE.adv_cb(cb, buf)     receive advertisements: cb(svc, manu), nil stops the scan
  BLE.adv_watch(mac, type)  only from this address, until the next restart
  BLE.conn_cb(cb, buf)    result of run() and notifications: cb(error, op, uuid, handle),
                          nil disconnects
  BLE.set_MAC(mac, type), BLE.set_svc(uuid), BLE.set_chr(uuid)
  BLE.run(op)             1 = read, 3 = subscribe, connects if needed
  BLE.loop()              delivers one event, call it often

  Only the worker task uses the BLE library. Berry sends it jobs, and everything for Berry
  goes through the ring buffer, so callbacks run only in BLE.loop().

  SPDX-License-Identifier: GPL-3.0-or-later
*/

#if defined(USE_MI_ESP32) || defined(USE_BLE_ESP32) || defined(FIRMWARE_BLUETOOTH)
#error "berry_ble replaces the BLE drivers of Tasmota, remove USE_MI_ESP32, USE_BLE_ESP32 and FIRMWARE_BLUETOOTH"
#endif

#include <Arduino.h>
#include <WiFi.h>
#include <NimBLEDevice.h>
#include <atomic>
#include "esp_wifi.h"
#include "freertos/queue.h"
#include "freertos/ringbuf.h"
#ifdef CONFIG_ESP_HOSTED_ENABLE_BT_NIMBLE
#include "esp32-hal-hosted.h"
#endif
#include "berry.h"

namespace {

enum : uint8_t {
  OP_READ = 1, OP_SUBSCRIBE = 3, OP_DISCONNECTED = 5, OP_NOTIFICATION = 103,  // same as MI32
  OP_ADVERT = 200,                                                            // events only
  OP_WAKE, OP_WATCH                                                           // jobs only
};

enum {  // same as MI32
  ERR_NONE = 0, ERR_NO_CONNECT = 1, ERR_NO_SERVICE = 3, ERR_NO_CHARACTERISTIC = 4,
  ERR_CAN_NOT_READ = 5, ERR_CAN_NOT_NOTIFY = 6
};

constexpr size_t MAC_LEN = 6;
constexpr size_t UUID_LEN = 37;               // as text, with the final 0
constexpr size_t ADV_HEADER = MAC_LEN + 3;    // MAC, address type, RSSI, length of the payload
constexpr size_t MAX_DATA = 255;
constexpr size_t RING_SIZE = 4096;

struct Job {
  uint32_t link;                              // see below
  uint8_t op;
  uint8_t type;
  uint8_t mac[MAC_LEN];
  char svc[UUID_LEN];
  char chr[UUID_LEN];
};

struct Event {
  uint32_t link;
  int error;
  uint16_t uuid;
  uint16_t handle;
  uint16_t len;
  uint8_t op;
  uint8_t data[ADV_HEADER + MAX_DATA];        // only len bytes are sent
};

struct Callback {
  void *func;
  uint8_t *buf;
  size_t size;
};

bool failed = false;                          // no retry until restart
std::atomic<bool> started{false};
std::atomic<bool> scanning{false};            // scan while not connected
// Number of the connection, incremented when Berry ends it: results, notifications and jobs
// of an older one are ignored.
std::atomic<uint32_t> link{1};
std::atomic<uint32_t> linked{0};              // the one that was connected last
RingbufHandle_t events = nullptr;
QueueHandle_t jobs = nullptr;
NimBLEClient *client = nullptr;               // worker task only, never deleted
Callback adv, conn;                           // Berry task only
Job next;                                     // Berry task only, set by set_MAC() etc.

/* ---------------------------------------- events ---------------------------------------- */

void post(Event &ev, const uint8_t *data, size_t len, TickType_t wait) {
  ev.len = len > MAX_DATA ? MAX_DATA : len;
  if (ev.len) memcpy(ev.data, data, ev.len);
  xRingbufferSend(events, &ev, offsetof(Event, data) + ev.len, wait);
}

void wake() {
  Job job{};
  job.op = OP_WAKE;
  xQueueSend(jobs, &job, 0);                  // when it is full the worker is awake
}

uint16_t uuid16(const NimBLEUUID &uuid) {
  if (uuid.bitSize() == 0) return 0;
  const uint8_t *v = uuid.getValue() + (uuid.bitSize() == BLE_UUID_TYPE_128 ? 12 : 0);
  return v[0] | v[1] << 8;
}

class ScanCallbacks : public NimBLEScanCallbacks {
  void onResult(const NimBLEAdvertisedDevice *dev) override {
    if (!scanning) return;
    // Keep room for the connection. An empty buffer reports only RING_SIZE / 2 - 8.
    if (xRingbufferGetCurFreeSize(events) < RING_SIZE / 4) return;
    const auto &payload = dev->getPayload();
    const size_t len = payload.size() > MAX_DATA ? MAX_DATA : payload.size();
    const uint8_t *mac = dev->getAddress().getVal();
    Event ev;
    ev.link = 0;
    ev.error = 0;
    ev.uuid = 0;
    ev.handle = 0;
    ev.op = OP_ADVERT;
    for (size_t i = 0; i < MAC_LEN; i++) ev.data[i] = mac[MAC_LEN - 1 - i];
    ev.data[6] = dev->getAddressType();
    ev.data[7] = (uint8_t)dev->getRSSI();
    ev.data[8] = len;
    if (len) memcpy(ev.data + ADV_HEADER, payload.data(), len);
    ev.len = ADV_HEADER + len;
    xRingbufferSend(events, &ev, offsetof(Event, data) + ev.len, 0);
  }
} scanCallbacks;

class ClientCallbacks : public NimBLEClientCallbacks {
  void onDisconnect(NimBLEClient *, int reason) override {
    Event ev;
    ev.link = linked;
    ev.error = reason;
    ev.uuid = 0;
    ev.handle = 0;
    ev.op = OP_DISCONNECTED;
    post(ev, nullptr, 0, pdMS_TO_TICKS(100));
    wake();                                   // scan again
  }
} clientCallbacks;

/* ---------------------------------------- worker ---------------------------------------- */

bool connected() {
  return client != nullptr && client->isConnected();
}

// Berry ended the connection
void disconnect_old() {
  if (!connected() || linked == link) return;
  client->disconnect();
  for (int i = 0; i < 200 && client->isConnected(); i++) vTaskDelay(pdMS_TO_TICKS(10));
}

bool connect(const Job &job) {
  if (connected()) return true;
  if (linked == job.link) return false;       // lost, Berry gets or already has the event
  NimBLEDevice::getScan()->stop();
  if (client == nullptr) {
    client = NimBLEDevice::createClient();
    if (client == nullptr) return false;
    client->setClientCallbacks(&clientCallbacks, false);
  }
  linked = job.link;                          // before connect(), the connection can be lost at once
  // No MTU exchange: some devices start it themselves, then the library would report an
  // error and disconnect. Long values are read in parts.
  if (!client->connect(NimBLEAddress(job.mac, job.type), true, false, false)) {
    linked = 0;
    return false;
  }
  client->updateConnParams(8, 16, 0, 1000);   // 10 to 20 ms, lost after 10 s
  return true;
}

void notified(uint32_t id, NimBLERemoteCharacteristic *chr, const uint8_t *data, size_t len) {
  Event ev;
  ev.link = id;
  ev.error = 0;
  ev.uuid = uuid16(chr->getUUID());
  ev.handle = chr->getHandle();
  ev.op = OP_NOTIFICATION;
  post(ev, data, len, pdMS_TO_TICKS(5));
}

void execute(const Job &job) {
  if (job.link != link) return;
  const NimBLEUUID uuid{std::string(job.chr)};
  NimBLEAttValue value;
  Event ev;
  ev.link = job.link;
  ev.error = ERR_NONE;
  ev.uuid = uuid16(uuid);
  ev.handle = 0;
  ev.op = job.op;
  if (!connect(job)) {
    ev.error = ERR_NO_CONNECT;
  } else if (job.link != link) {
    return;                                   // Berry did not wait
  } else {
    NimBLERemoteService *svc = client->getService(NimBLEUUID(std::string(job.svc)));
    NimBLERemoteCharacteristic *chr = svc ? svc->getCharacteristic(uuid) : nullptr;
    if (svc == nullptr) {
      ev.error = ERR_NO_SERVICE;
    } else if (chr == nullptr) {
      ev.error = ERR_NO_CHARACTERISTIC;
    } else if (job.op == OP_READ) {
      if (chr->canRead()) value = chr->readValue();
      if (value.size() == 0) ev.error = ERR_CAN_NOT_READ;
    } else {
      const uint32_t id = job.link;
      if (!(chr->canNotify() || chr->canIndicate()) ||
          !chr->subscribe(chr->canNotify(),
                          [id](NimBLERemoteCharacteristic *c, uint8_t *data, size_t len, bool) {
                            notified(id, c, data, len);
                          }, true)) {
        ev.error = ERR_CAN_NOT_NOTIFY;
      }
    }
    if (chr) ev.handle = chr->getHandle();
  }
  post(ev, value.data(), value.size(), pdMS_TO_TICKS(1000));
}

void watch(const Job &job) {
  NimBLEScan *scan = NimBLEDevice::getScan();
  scan->stop();                               // the list cannot be changed while it is in use
  if (NimBLEDevice::whiteListAdd(NimBLEAddress(job.mac, job.type))) {
    scan->setFilterPolicy(BLE_HCI_SCAN_FILT_USE_WL);
  }
}

void worker(void *) {
  NimBLEScan *scan = NimBLEDevice::getScan();
  scan->setScanCallbacks(&scanCallbacks, true);
  scan->setActiveScan(false);
  scan->setMaxResults(0);                     // do not store them
  Job job;
  for (;;) {
    // the timeout starts a scan again that ended by itself
    if (xQueueReceive(jobs, &job, pdMS_TO_TICKS(1000)) == pdTRUE) {
      disconnect_old();
      switch (job.op) {
        case OP_READ:
        case OP_SUBSCRIBE: execute(job); break;
        case OP_WATCH:     watch(job); break;
      }
    }
    disconnect_old();
    const bool scan_now = scanning && !connected();
    if (scan_now != scan->isScanning()) {
      if (scan_now) scan->start(0, false); else scan->stop();
    }
  }
}

/* ---------------------------------------- Berry ----------------------------------------- */

// The radio needs the sleep mode of Wi-Fi when it is shared with BLE
bool start() {
  if (!WiFi.getSleep()) WiFi.setSleep(true);
#ifdef CONFIG_ESP_HOSTED_ENABLE_BT_NIMBLE
  if (!hostedInitBLE()) return false;         // ESP32-P4: the radio is in another chip
#endif
  events = xRingbufferCreate(RING_SIZE, RINGBUF_TYPE_NOSPLIT);
  jobs = xQueueCreate(8, sizeof(Job));
  if (events == nullptr || jobs == nullptr) return false;
  started = true;
  return NimBLEDevice::init("") &&
         xTaskCreatePinnedToCore(worker, "berry_ble", 8192, nullptr, 2, nullptr, 0) == pdPASS;
}

// called by `import BLE` with the module, returns it
int m_init(bvm *vm) {
  if (failed) be_raise(vm, "internal_error", "BLE: cannot start, restart needed");
  if (!started) {
    if (!Network.isOnline()) be_raise(vm, "ble_error", "BLE: no network yet");
    if (!start()) {
      failed = true;
      be_raise(vm, "internal_error", "BLE: cannot start");
    }
  }
  be_pushvalue(vm, 1);
  be_return(vm);
}

void send(bvm *vm, Job &job, uint8_t op) {
  job.op = op;
  job.link = link;
  if (xQueueSend(jobs, &job, 0) != pdTRUE) be_raise(vm, "ble_error", "BLE: busy");
}

// arguments (cb, buf), false without a callback
bool get_callback(bvm *vm, Callback &cb, size_t min_size) {
  cb = {};
  if (be_top(vm) < 1 || be_isnil(vm, 1)) return false;
  size_t size = 0;
  void *buf = be_top(vm) >= 2 && be_isbytes(vm, 2) ? (void *)be_tobytes(vm, 2, &size) : nullptr;
  if (!be_iscomptr(vm, 1) || buf == nullptr || size < min_size) {
    be_raise(vm, "value_error", "BLE: callback and buffer needed");
  }
  cb = {be_tocomptr(vm, 1), (uint8_t *)buf, size};
  return true;
}

void get_mac(bvm *vm, Job &job) {
  size_t size = 0;
  const void *mac = be_top(vm) >= 1 && be_isbytes(vm, 1) ? be_tobytes(vm, 1, &size) : nullptr;
  if (mac == nullptr || size != MAC_LEN) be_raise(vm, "value_error", "BLE: wrong size of MAC");
  memcpy(job.mac, mac, MAC_LEN);
  const int type = be_top(vm) >= 2 && be_isint(vm, 2) ? be_toint(vm, 2) : 0;
  job.type = type >= 0 && type < 4 ? type : 0;
}

void get_uuid(bvm *vm, char *uuid) {
  if (be_top(vm) < 1 || !be_isstring(vm, 1) || strlen(be_tostring(vm, 1)) >= UUID_LEN) {
    be_raise(vm, "value_error", "BLE: wrong UUID");
  }
  strcpy(uuid, be_tostring(vm, 1));
}

int m_adv_cb(bvm *vm) {
  scanning = get_callback(vm, adv, ADV_HEADER);
  wake();
  be_return_nil(vm);
}

int m_adv_watch(bvm *vm) {
  Job job{};
  get_mac(vm, job);
  send(vm, job, OP_WATCH);
  be_return_nil(vm);
}

int m_conn_cb(bvm *vm) {
  if (!get_callback(vm, conn, 2)) {
    link++;
    wake();
  }
  be_return_nil(vm);
}

int m_set_mac(bvm *vm) {
  get_mac(vm, next);
  be_return_nil(vm);
}

int m_set_svc(bvm *vm) {
  get_uuid(vm, next.svc);
  be_return_nil(vm);
}

int m_set_chr(bvm *vm) {
  get_uuid(vm, next.chr);
  be_return_nil(vm);
}

int m_run(bvm *vm) {
  const int op = be_top(vm) >= 1 && be_isint(vm, 1) ? be_toint(vm, 1) : 0;
  if (op != OP_READ && op != OP_SUBSCRIBE) be_raise(vm, "value_error", "BLE: unknown operation");
  if (conn.func == nullptr) be_raise(vm, "ble_error", "BLE: no conn_cb");
  send(vm, next, op);
  be_return_nil(vm);
}

// position of the service and manufacturer data in the buffer, 0 = none
void call_adv(size_t len) {
  int svc = 0;
  int manu = 0;
  for (size_t i = ADV_HEADER; i < len;) {
    const size_t field = adv.buf[i];
    if (field == 0 || field > len - i - 1) break;
    if (field >= 3 && adv.buf[i + 1] == 0x16) svc = i + 2;
    if (field >= 3 && adv.buf[i + 1] == 0xFF) manu = i + 2;
    i += field + 1;
  }
  ((void (*)(int, int))adv.func)(svc, manu);
}

int m_loop(bvm *vm) {
  size_t size = 0;
  Event *ev = (Event *)xRingbufferReceive(events, &size, 0);
  if (ev != nullptr) {
    // copy and free it first, the callback can take long or call this module
    const int error = ev->error;
    const int op = ev->op;
    const int uuid = ev->uuid;
    const int handle = ev->handle;
    size_t len = ev->len;
    const bool is_adv = op == OP_ADVERT && adv.func != nullptr;
    const bool is_conn = op != OP_ADVERT && conn.func != nullptr && ev->link == link;
    if (is_adv) {
      if (len > adv.size) len = adv.size;
      memcpy(adv.buf, ev->data, len);
    } else if (is_conn) {
      if (len > conn.size - 1) len = conn.size - 1;
      conn.buf[0] = len;
      memcpy(conn.buf + 1, ev->data, len);
    }
    vRingbufferReturnItem(events, ev);
    if (is_adv) call_adv(len);
    if (is_conn) ((void (*)(int, int, int, int))conn.func)(error, op, uuid, handle);
  }
  be_return_nil(vm);
}

const bntvmodobj_t attributes[] = {
  {"init", m_init},
  {"loop", m_loop},
  {"adv_cb", m_adv_cb},
  {"adv_watch", m_adv_watch},
  {"conn_cb", m_conn_cb},
  {"set_MAC", m_set_mac},
  {"set_svc", m_set_svc},
  {"set_chr", m_set_chr},
  {"run", m_run},
};

}  // namespace

extern "C" {

be_extern_native_module(BLE);                 // gives the constant external linkage
const bntvmodule_t be_native_module(BLE) = {
  "BLE", attributes, sizeof(attributes) / sizeof(attributes[0]), nullptr
};

// Tasmota turns the sleep mode off with `Sleep 0` or `SetOption127 1`, also when it connects
// again. Together with BLE this stops the device, so keep the sleep mode on.
esp_err_t __real_esp_wifi_set_ps(wifi_ps_type_t type);
esp_err_t __wrap_esp_wifi_set_ps(wifi_ps_type_t type) {
  return __real_esp_wifi_set_ps(started && type == WIFI_PS_NONE ? WIFI_PS_MIN_MODEM : type);
}

}
