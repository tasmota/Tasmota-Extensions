# Oral-B iO display: brushing mode, timer and the four pacer zones.
# Runs in the background and covers the screen only while the brush is in use.
# The brush is found by its BLE advertisement and then connected while it is in use. If that
# fails, the app goes on with the advertisements. The payloads are in docs/ble-protocol.md

class OralB
  static COMPANY = 0x00DC       # Procter & Gamble
  static ADV_LEN = 11           # length of the brush data after the company id
  static ZONES = 4
  static FINISHED = 7           # zone number when all zones are done
  static HOLD = 45              # seconds on screen after brushing
  static READY_HOLD = 15        # seconds on screen without brushing
  static MENU_HOLD = 90         # the same while the brush stays in its menu
  static MODE_HOLD = 3          # seconds the mode replaces the timer when it is changed
  static TRIES = 4              # attempts to read the summary, the last one only the battery
  static LINKS = 2              # attempts to connect, a failed one can block for 30 seconds
  static LINK_PAUSE = 5         # seconds until the next one
  static LINK_TIME = 10         # seconds to subscribe
  static BLIND = 10             # most seconds with unknown pressure to still show the correct one
  static STEPS = [              # after connecting: 3 = subscribe, 1 = read
      [3, "04"], [3, "08"], [3, "0B"], [3, "07"], [3, "09"],
      [1, "05"], [1, "04"], [1, "07"], [1, "09"], [1, "29"]
    ]
  static IDLE = 2
  static RUNNING = 3
  static CHARGING = 4
  static MENU = 8
  static SLEEPING = 115
  static SILENCE = 20           # seconds without advertisement: the brush was off
  static HIGH = 0x80            # pressure in the flags
  static NORMAL = 0x40
  static BUTTONS = 0x0C         # power and mode button in the flags
  static STATES = {
      1:"Starting", 2:"Ready", 3:"Brushing", 4:"Charging", 5:"Setup", 8:"Menu",
      9:"Finished", 10:"Finished", 115:"Sleeping"
    }
  static MODES = {
      0:"DAILY CLEAN", 1:"SENSITIVE", 2:"GUM CARE", 3:"WHITEN", 4:"INTENSE",
      5:"SUPER SENSITIVE", 6:"TONGUE CLEAN", 8:"SETTINGS",
      11:"SMART ADAPT", 12:"GENTLE WHITE"
    }
  static LIT = [1, 5, 8]        # starting, setup, menu: the display of the brush stays on
  static USED = [1, 3, 8]       # starting, brushing, menu: connect
  static QUIET = [2, 4, 9, 10]  # idle, charging, summary: read the summary
  static UUID = ["A0F0FF", "-5047-4D53-8208-4F72616C2D42"]
  static COLOR_REST = 0x303030
  static COLOR_ZONE = 0x1FA3EC
  static COLOR_IDEAL = 0x2ECC71
  static COLOR_HIGH = 0xFF3B30
  static COLOR_TEXT = 0xFFFFFF
  static COLOR_INFO = 0xA0A0A0

  var buf, adv_cb               # advertisement, written by the BLE driver
  var rbuf, conn_cb             # data of the connected brush, written by the BLE driver
  var poll                      # fast loop closure
  var ble                       # nil = not started, true = listening, false = not available
  var only                      # MAC to follow as hex string, nil for any brush
  var brushes                   # MAC -> [state, flags, mode, time, millis()] of the last advertisement
  var mac, addr, proto, quiet   # brush in use
  var mode, mode_last           # brushing mode, millis() of its change while the timer is shown
  var time, high, ideal         # seconds of brushing, with high and with correct pressure
  var known, blind              # connected and got the pressure, seconds of brushing without it
  var zone, zone_start          # zone from the brush, seconds of brushing when it began
  var zone_sec                  # seconds for one zone, learned while brushing
  var shown                     # last value drawn for each zone
  var color                     # of the timer, shows the pressure
  var visible, last             # overlay is shown, millis() of the last activity
  var woken                     # millis() when the display of the brush was last turned on
  var session                   # the overlay shows the timer or the result, not only the mode
  var tries, reading            # summary
  var full                      # reading the summary, not only the battery
  var stored                    # start and id of the last known summary, to detect an old one
  var step, pending             # connected: position in STEPS, the next one can be started
  var got                       # the driver had a notification, there can be more
  var links, linked, dropped    # attempts to connect, millis() of connecting and disconnecting
  var live                      # [state, flags, mode, zone, time] of the connected brush
  var percent                   # battery, nil = unknown
  var panel, arcs, name, battery, info
  var minutes, seconds          # timer
  var split                     # where they meet, from the left and from the right side
  var info_y, info_line         # position and line height of info

  def init()
    import persist
    # The driver copies up to 9 + 255 bytes, a smaller buffer would be overrun
    self.buf = bytes(-264)
    self.rbuf = bytes(-256)
    self.only = persist.find('oralb_mac')
    self.brushes = {}
    self.visible = false
    self.session = false
    self.reading = false
    self.time = 0
    self.zone = 0
    self.zone_start = 0
    self.zone_sec = 30
    self.color = self.COLOR_TEXT
    self.last = 0
    self.woken = 0
    self.high = 0
    self.ideal = 0
    self.blind = 0
    self.known = false
    self.tries = 0
    self.links = 0
    self.pending = false
    self.build()
    self.start_ble()
    tasmota.add_driver(self)
  end

  # font as "name.ttf-size" or "embedded-size", same as in HASPmota
  def font(name, fallback)
    import string
    for f: [name, fallback]
      var font
      try
        var p = string.split(f, '-')
        var px = int(p[-1])
        if string.endswith(p[0], '.ttf', true)
          font = lv.load_freetype_font(p[0], px, 0)     # nil if the file is missing
        else
          font = lv.font_embedded(p[0], px)
        end
      except ..
      end
      if font return font end
      log(f"ORB: cannot load font {f}", 1)
    end
  end

  # The system layer is above all screens and above page 0 of HASPmota, so other
  # applications can keep updating and changing their pages below.
  def build()
    import persist
    lv.start()
    var w = lv.get_hor_res()
    var h = lv.get_ver_res()
    var d = (w < h ? w : h) - 8                 # ring diameter
    var width = d / 9                           # line width of the ring
    # the round line ends reach half a line width into the gap between the zones
    var gap = (width / 2 + 4) * 57 / ((d - width) / 2) + 1
    self.panel = lv.obj(lv.layer_sys())
    self.panel.set_hidden(true)
    self.panel.set_pos(0, 0)
    self.panel.set_size(w, h)
    self.panel.set_scrollable(false)
    self.panel.set_style_radius(0, 0)
    self.panel.set_style_border_width(0, 0)
    self.panel.set_style_pad_all(0, 0)
    self.panel.set_style_bg_color(lv.color(0x000000), 0)
    self.panel.set_style_bg_opa(255, 0)
    self.arcs = []
    self.shown = []
    for i: 0..self.ZONES-1
      var start = 270 + i * 90                  # clockwise from the top
      var a = lv.arc(self.panel)
      a.set_size(d, d)
      a.center()
      a.set_clickable(false)
      a.set_bg_angles((start + gap) % 360, (start + 90 - gap) % 360)
      a.set_range(0, 100)
      a.set_value(0)                            # unset, LVGL draws its default from 135 to 270 degrees
      a.set_style_bg_opa(0, 0)
      a.set_style_border_width(0, 0)
      a.set_style_pad_all(0, 0)
      a.set_style_opa(0, lv.PART_KNOB)          # the theme draws a circle at the value
      a.set_style_arc_width(width, 0)
      a.set_style_arc_width(width, lv.PART_INDICATOR)
      a.set_style_arc_color(lv.color(self.COLOR_REST), 0)
      a.set_style_arc_color(lv.color(self.COLOR_ZONE), lv.PART_INDICATOR)
      self.arcs.push(a)
      self.shown.push(0)
    end
    var clockFont = self.font(persist.find('oralb_clock_font', 'seg7-48'), 'seg7-48')
    var textFont = self.font(persist.find('oralb_text_font', 'montserrat-20'), 'montserrat-20')
    # Two texts, so that the timer does not move when the digits have different widths
    self.minutes = self.label(0, clockFont)
    self.seconds = self.label(0, clockFont)
    self.minutes.set_text("0:")
    self.seconds.set_text("00")
    self.panel.update_layout()
    var left = (w + self.minutes.get_width() - self.seconds.get_width()) / 2    # 0:00 is centered
    self.split = [left, left - w]
    self.name = self.label(0, textFont)         # the digits font has no letters
    self.name.set_width(d - 2 * width - 16)     # wrap long names inside the ring
    self.name.set_style_text_color(lv.color(self.COLOR_TEXT), 0)
    self.battery = self.label(-d / 4, textFont) # 25% from the top
    self.info_y = d / 4                         # 25% from the bottom
    self.info = self.label(self.info_y, textFont)
    self.info.update_layout()
    self.info_line = self.info.get_height()     # one line, lv_font has no get_line_height()
    self.note("")
    self.info.set_recolor(true)
  end

  def label(y, font)
    var l = lv.label(self.panel)
    l.set_style_text_font(font, 0)
    l.set_style_text_align(lv.TEXT_ALIGN_CENTER, 0)
    l.set_style_text_color(lv.color(self.COLOR_INFO), 0)
    l.set_text("")
    l.align(lv.ALIGN_CENTER, 0, y)
    return l
  end

  # BLE starts only after the network is up, until then `import BLE` raises 'ble_error'.
  # The app is loaded earlier, so every_second() tries again.
  def start_ble()
    try
      import BLE
      import cb
      self.adv_cb = cb.gen_cb(/ svc, manu -> self.advert(manu))
      self.conn_cb = cb.gen_cb(/ err, op, uuid -> self.conn(err, op, uuid))
      BLE.adv_cb(self.adv_cb, self.buf)
      # BLE.loop() delivers one event. The MI32 driver of Tasmota keeps only one advertisement
      # and drops all others until it is fetched, so with many devices around the brush would
      # often be missed. Fetch several notifications to catch up when the device was busy.
      self.poll = def ()
        var n = 8
        self.got = true
        while self.got && n > 0
          self.got = false
          BLE.loop()
          n -= 1
        end
        if self.pending self.subscribe() end
      end
      tasmota.add_fast_loop(self.poll)
      self.ble = true
      log("ORB: BLE ready", 2)
    except .. as e, m
      if e == 'ble_error' return end
      self.ble = false
      log(f"ORB: cannot use BLE, see docs/tasmota-build.md ({e}: {m})", 1)
    end
  end

  # called for every advertisement in range, so leave quickly
  def advert(manu)
    if self.step != nil return end              # connected
    var b = self.buf
    if manu == 0 || b[manu-2] != self.ADV_LEN + 3 || b.get(manu, 2) != self.COMPANY return end
    var mac = b[0..5].tohex()
    if self.only && self.only != mac return end
    var brush = self.brushes.find(mac)
    if brush == nil
      log(f"ORB: brush {mac}", 2)
      brush = [nil, b[manu+6], b[manu+9], b[manu+7] * 60 + b[manu+8], 0]
      self.brushes[mac] = brush
      if self.only self.watch(b[0..5], b[6]) end
    elif tasmota.millis() - brush[4] > self.SILENCE * 1000
      brush[0] = nil
    end
    var now = [b[manu+5], b[manu+6], b[manu+9], b[manu+10] & 7, b[manu+7] * 60 + b[manu+8]]
    if !self.event(mac, now) return end
    self.addr = b[0..6]                         # MAC and address type
    self.proto = b[manu+2]
    if self.visible && !self.reading && self.links < self.LINKS && self.USED.find(now[0]) != nil &&
      (self.dropped == nil || tasmota.millis() - self.dropped > self.LINK_PAUSE * 1000)
      self.live = now
      self.link()
    end
  end

  # new data of a brush: [state, flags, mode, zone, time], returns true if it is the one in use
  def event(mac, now)
    var brush = self.brushes[mac]
    var state = now[0]
    var flags = now[1]
    var mode = now[2]
    var time = now[4]
    var active = state == self.RUNNING || (state == self.MENU && time > brush[3])
    var changed = mode != brush[2]
    var woken = state != self.SLEEPING &&
      (changed || (flags & ~brush[1] & self.BUTTONS) != 0 || self.wakes(brush[0], state))
    brush[0] = state
    brush[1] = flags
    brush[2] = mode
    brush[4] = tasmota.millis()
    if self.mac != mac
      # do not let a second brush interrupt, only brushing replaces the mode of another one
      if self.session || !(active || (woken && !self.visible))
        brush[3] = time
        return false
      end
      self.mac = mac
      self.percent = nil
      self.stored = nil
    end
    # keep the last time when the brush resets its timer after brushing
    if active || !self.session || time > brush[3] brush[3] = time end
    self.mode = mode
    self.quiet = self.QUIET.find(state) != nil
    if active || self.session
      if self.session && changed self.mode_last = tasmota.millis() end
      self.update(active, flags, now[3], time)
    else
      self.ready(state, woken)
    end
    return true
  end

  # Let the radio deliver only this brush, packets of other devices displace its own.
  # The driver cannot undo this until the next restart, so only with a configured brush.
  def watch(mac, kind)
    import BLE
    try
      BLE.adv_watch(mac, kind)
    except .. as e, m
      log(f"ORB: cannot filter the brush ({e}: {m})", 2)
    end
  end

  # Does the display of the brush turn on with this change of the state? The brush also
  # advertises with a dark display, so the state alone is not enough.
  def wakes(before, state)
    if state == before return false end
    if state == self.IDLE                       # taken from the charger or woken up, not the end of brushing
      return before == nil || before == self.CHARGING || before == self.SLEEPING
    end
    if state == self.CHARGING return before != nil end
    return self.STATES.find(state) != nil
  end

  # not brushing: show the mode and the state
  def ready(state, woken)
    if state == self.SLEEPING
      self.show(false)
    elif woken || self.visible
      var now = tasmota.millis()
      if woken self.woken = now end
      # a menu that nobody uses does not keep the overlay forever
      if woken || (self.LIT.find(state) != nil && now - self.woken < (self.MENU_HOLD - self.READY_HOLD) * 1000)
        self.last = now
      end
      self.show_battery()
      self.note(self.STATES.find(state, ""))
      self.draw()
      self.show(true)
    end
  end

  # The length of a zone is a setting of the brush. It is learned after the first zone and
  # adjusted with every other one.
  def enter(zone, time)
    var before = self.zone
    self.zone = zone
    if zone == 0 return end                     # mode without zones
    var next = before > 0 && (zone == before + 1 || zone == self.FINISHED)
    if next && time - self.time <= 2            # otherwise the change was missed
      var sec = (time - self.zone_start + 2) / 5 * 5      # can be seen a little early or late
      if sec >= 10 self.zone_sec = sec end
    end
    if zone == self.FINISHED return end
    self.zone_start = next ? time : (zone - 1) * self.zone_sec
    if self.zone_start > time self.zone_start = time end
  end

  def update(active, flags, zone, time)
    var high = (flags & self.HIGH) != 0
    self.color = self.COLOR_TEXT                # low pressure or not brushing
    if active
      if high
        self.color = self.COLOR_HIGH
      elif (flags & self.NORMAL) != 0
        self.color = self.COLOR_IDEAL
      end
      var start = !self.session || time < self.time
      if start
        self.session = true
        self.mode_last = nil
        self.high = 0
        self.ideal = 0
        self.blind = time                       # missed before the first data
        self.time = time
        self.zone = 0
      end
      if start || self.tries > 0 self.clear() end
      if time > self.time
        var sec = time - self.time
        if high self.high += sec
        elif !self.known self.blind += sec      # low and correct look the same
        elif (flags & self.NORMAL) != 0 self.ideal += sec end
      end
      if zone != self.zone self.enter(zone, time) end
      self.last = tasmota.millis()
    elif time < self.time
      time = self.time                          # keep the result when the brush resets its timer
    end
    self.time = time
    self.draw()
    self.show(true)
  end

  def draw()
    for i: 0..self.ZONES-1
      var done = self.session && (self.zone == self.FINISHED || i < self.zone - 1)
      var val = done ? 100 : 0
      if self.session && i == self.zone - 1 && !done
        val = (self.time - self.zone_start) * 100 / self.zone_sec
        if val > 99 val = 99 end                # done only when the brush moves on
      end
      if self.shown[i] != val                   # drawing the wide lines is slow
        self.shown[i] = val
        self.arcs[i].set_value(val)
      end
    end
    if self.session && self.mode_last == nil
      self.name.set_text("")
      self.minutes.set_text(f"{self.time / 60}:")
      self.seconds.set_text(f"{self.time % 60:02d}")
      self.minutes.set_style_text_color(lv.color(self.color), 0)
      self.seconds.set_style_text_color(lv.color(self.color), 0)
    else
      self.minutes.set_text("")
      self.seconds.set_text("")
      self.name.set_text(self.MODES.find(self.mode, f"Mode {self.mode}"))
    end
  end

  def show(on)
    if !on
      self.session = false
      self.links = 0
    end
    if self.visible != on
      self.visible = on
      self.panel.set_hidden(!on)
    end
  end

  def clear()
    self.tries = 0
    self.battery.set_text("")
    self.note("")
  end

  # text below the timer, the third line needs the timer and the text half a line higher
  def note(text, lines)
    var y = lines == 3 ? -self.info_line / 2 : 0
    self.minutes.align(lv.ALIGN_RIGHT_MID, self.split[1], y)
    self.seconds.align(lv.ALIGN_LEFT_MID, self.split[0], y)
    self.info.align(lv.ALIGN_CENTER, 0, self.info_y + y)
    self.info.set_text(text)
  end

  def every_second()
    if self.ble == nil self.start_ble() end
    var now = tasmota.millis()
    if self.step != nil
      if !self.visible && !self.reading
        self.drop()
      elif self.step < size(self.STEPS) && now - self.linked > self.LINK_TIME * 1000
        log("ORB: brush does not answer", 2)
        self.drop()
      elif !self.session
        self.ready(self.live[0], false)         # the connected brush reports only changes
      end
    end
    if !self.visible return end
    if self.mode_last != nil && now - self.mode_last >= self.MODE_HOLD * 1000
      self.mode_last = nil
      self.draw()
    end
    var idle = (now - self.last) / 1000
    if idle >= (self.session ? self.HOLD : self.READY_HOLD)
      self.show(false)
    elif self.session && self.quiet && !self.reading && !self.linking() && self.tries < self.TRIES && idle >= 3 + self.tries * 7
      # the brush needs a moment to store the session
      if self.tries == 0
        self.measured()
        self.show_battery()
      end
      self.tries += 1
      self.read()
    end
  end

  def char(id)
    return self.UUID[0] + id + self.UUID[1]
  end

  # start an operation of the driver, it connects the brush if needed
  def run(op, id)
    import BLE
    try
      BLE.conn_cb(self.conn_cb, self.rbuf)
      BLE.set_MAC(self.addr[0..5], self.addr[6])
      BLE.set_svc(self.char("00"))
      BLE.set_chr(self.char(id))
      BLE.run(op, op == 3)                      # subscribe with response
      return true
    except .. as e, m
      log(f"ORB: cannot use the brush ({e}: {m})", 2)
      self.drop()
      return false
    end
  end

  # connect the brush to get every change at once, and the pressure
  def link()
    self.links += 1
    self.linked = tasmota.millis()
    self.step = 0
    self.known = false
    self.subscribe()
  end

  def linking()
    return self.step != nil && self.step < size(self.STEPS)
  end

  def subscribe()
    self.pending = false
    if self.linking() self.run(self.STEPS[self.step][0], self.STEPS[self.step][1]) end
  end

  # disconnect and continue with the advertisements
  def drop()
    import BLE
    BLE.conn_cb(nil, nil)
    self.step = nil
    self.known = false
    self.pending = false
    self.reading = false
    self.dropped = tasmota.millis()
    var brush = self.brushes.find(self.mac)
    if brush brush[4] = self.dropped end        # it was not silent
  end

  # called by the driver: 103 = notification, 5 = disconnected, others = result of run()
  def conn(err, op, uuid)
    var d = self.rbuf[1..self.rbuf[0]]
    if op == 103
      self.got = true
      if self.step != nil self.notify(uuid, d) end
    elif self.reading
      self.read_done(err, op, d)
    elif op == 5
      log(f"ORB: brush disconnected, reason {err}", 2)
      self.drop()
    elif self.linking()
      if err == 1
        log("ORB: cannot connect the brush", 2)
        self.drop()
        return
      end
      if err log(f"ORB: no data from {self.STEPS[self.step][1]}, error {err}", 2)
      elif op == 1 self.notify(uuid, d) end
      self.step += 1
      self.pending = self.linking()
      if !self.pending
        self.links = 0
        log("ORB: brush connected", 2)
      end
    end
  end

  # data of the connected brush
  def notify(uuid, d)
    if size(d) == 0 return end
    var i                                       # position in live
    var val = d[0]
    if uuid == 0xFF04 i = 0
    elif uuid == 0xFF07 i = 2
    elif uuid == 0xFF08 && size(d) > 1
      i = 4
      val = d[0] * 60 + d[1]
    elif uuid == 0xFF09
      i = 3
      val = val == 0xFF ? self.FINISHED : (val < self.ZONES ? val + 1 : 0)
    elif uuid == 0xFF0B
      i = 1
      self.known = true
      val = val == 2 ? self.HIGH : (val == 1 ? self.NORMAL : 0)
    elif uuid == 0xFF05
      self.percent = val
    elif uuid == 0xFF29 && size(d) >= 6
      # before or while brushing this is the previous session
      if !self.session || self.live[0] == self.RUNNING self.stored = d[0..5] end
    end
    if i == nil || self.live[i] == val return end
    self.live[i] = val
    self.event(self.mac, self.live)
  end

  # read the session summary, or only the battery when the protocol has no summary or the
  # brush did not store this session
  def read()
    self.full = self.proto >= 7 && self.proto <= 9 && self.tries < self.TRIES
    self.reading = self.run(1, self.full ? "29" : "05")
  end

  def read_done(err, op, d)
    self.drop()
    if err == 0 && op == 1
      self.summary(d)
    else
      log(f"ORB: read failed, error {err}", 2)
    end
  end

  def show_battery()
    self.battery.set_text(self.percent == nil ? "" : f"Batt. {self.percent}%")
    if self.percent != nil
      self.battery.set_style_text_color(lv.color(self.percent <= 20 ? self.COLOR_HIGH : self.COLOR_TEXT), 0)
    end
  end

  # Result measured by the app. The brush counts the seconds until the app is connected as
  # correct pressure. With too many of them only the high pressure is certain.
  def measured()
    log(f"ORB: measured {self.time} s, ideal {self.ideal}, high {self.high}, unknown {self.blind}", 2)
    if self.blind > self.BLIND
      self.result(nil, self.high, 0)
    else
      var ideal = self.ideal + self.blind
      self.result(ideal, self.high, self.time - ideal - self.high)
    end
  end

  # seconds with correct, high and low pressure, low only when it is more than high
  def result(ideal, high, low)
    var text = f"#{self.COLOR_HIGH:06X} High {self.duration(high)}#"
    if ideal != nil text = f"#{self.COLOR_IDEAL:06X} Ideal {self.duration(ideal)}#\n{text}" end
    if low > high text += f"\n#{self.COLOR_TEXT:06X} Low {self.duration(low)}#" end
    self.note(text, low > high ? 3 : 2)
  end

  def duration(sec)
    return sec < 60 ? f"{sec} s" : f"{sec / 60}:{sec % 60:02d}"
  end

  def summary(d)
    var kind = self.full ? "summary" : "battery"
    log(f"ORB: {kind} {d.tohex()}", 2)
    if !self.session || size(d) == 0 return end
    if self.full
      if size(d) < 21 return end                # 23 bytes with protocol 9
      if self.stored == d[0..5] return end      # previous session, try again
      var time = d.get(8, 2)
      if time < self.time - 5 || time > self.time + 5 return end
      self.stored = d[0..5]
      if time > self.time
        self.time = time
        self.draw()
      end
      self.percent = d[20]
      var high = d.get(10, 2)                   # 0.1 s
      var low = d.get(12, 2)
      var ideal = (time * 10 - high - low + 5) / 10
      self.result(ideal > 0 ? ideal : 0, (high + 5) / 10, (low + 5) / 10)
    else
      self.percent = d[0]
    end
    self.tries = self.TRIES
    self.show_battery()
  end

  def unload()
    tasmota.remove_driver(self)
    if self.ble
      import BLE
      import cb
      tasmota.remove_fast_loop(self.poll)
      BLE.adv_cb(nil)
      BLE.conn_cb(nil, nil)
      cb.free_cb(self.adv_cb)
      cb.free_cb(self.conn_cb)
    end
    self.panel.del()
  end
end

return OralB()
