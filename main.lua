-- BLE Explorer (M8). Pages on the left, the page on the right:
--   Scanner    Ctrl+R scans (5 s, extended and legacy); Enter connects to the advertiser
--   Device     the connected device's GATT tree; Enter reads, W writes (hex or text), N subscribes
--   Advertise  extended / legacy / periodic / iBeacon / Eddystone-URL, and a demo GATT server
--   HID        the Tab5 as a keyboard + mouse: type a test line, move the pointer, media keys
--   Capture    btsnoop capture of every HCI frame to the SD card (developer mode)
local ui       = require "tb.ui"
local ble      = require "tb.ble"
local timer    = require "tb.timer"
local settings = require "tb.settings"
local power    = require "tb.power"

local PAGES = { "Scanner", "Device", "Advertise", "HID", "Capture" }
local DEMO_SVC = "5ab50001-7ab5-4e0b-9c1e-1a2b3c4d5e6f"
local DEMO_RW  = "5ab50002-7ab5-4e0b-9c1e-1a2b3c4d5e6f"
local DEMO_CNT = "5ab50003-7ab5-4e0b-9c1e-1a2b3c4d5e6f"
local DEMO_UP  = "5ab50004-7ab5-4e0b-9c1e-1a2b3c4d5e6f"

local s = ui.state{ status = "", pages = {} }
local win, split, detail
local page = 1
local results = {}          -- last scan
local conn, tree, rows = nil, nil, {}
local demo = { srv = nil, adv = nil, count = 0, timer = nil, writes = 0, last = "" }
local adv = { ext = nil, other = nil, kind = "" }
local hid
local lock

local function hexs(b)
  return (b:gsub(".", function(c) return string.format("%02x", c:byte()) end))
end

local function printable(b)
  if b:match("^[%g ]*$") then return b end
  return nil
end

local function ensure_on()
  local st = ble.status()
  if st.mode == "on" then return true end
  s.status = "Turning Bluetooth on..."
  local ok, err = ble.enable(true)
  for _ = 1, 30 do
    if ble.status().mode == "on" then break end
    timer.sleep(100)
  end
  s.status = ""
  if ble.status().mode ~= "on" then return nil, err or "Bluetooth didn't start" end
  return true
end

local function hold(on)
  if on and not lock then lock = power.lock("net")
  elseif not on and lock then power.unlock(lock) lock = nil end
end

local page_timer
local scan_filter = ""
local filtered_results = {}

local function rebuild(build)
  if page_timer then timer.cancel(page_timer); page_timer = nil end
  if detail then detail:delete() end
  detail = split.right:column{ grow = 1 }
  build(detail)
  detail:label{ s.bind.status, style = "small", wrap = true }
end

local pages = {}

-- ---- Scanner -------------------------------------------------------------------------------

local function scan_items()
  local items = {}
  filtered_results = {}
  local q = scan_filter:lower()
  for _, r in ipairs(results) do
    local kind = r.legacy and "legacy" or ("ext " .. r.phy .. (r.secondary_phy and ("/" .. r.secondary_phy) or ""))
    local name = r.name or (r.fields.ibeacon and "iBeacon") or (r.fields.eddystone and ("Eddystone " .. r.fields.eddystone.type)) or ""
    if q == "" or name:lower():find(q, 1, true) or r.addr:lower():find(q, 1, true) then
      filtered_results[#filtered_results + 1] = r
      items[#items + 1] = string.format("%s  %s\t%d dBm · %s%s · %d B", name ~= "" and name or "(no name)", r.addr,
        r.rssi, kind, r.connectable and " · conn" or "", #r.data)
    end
  end
  return items
end

function pages.scanner(col)
  local st = ble.status()
  col:label{ "Scanner", style = "title" }
  col:label{ string.format("Bluetooth %s · controller: %s advertising sets, %s · max advertising data %d B",
    st.mode, tostring(st.adv_sets), st.phy_coded and "coded PHY" or "no coded PHY", st.max_adv_len or 0), style = "dim", wrap = true }
  local list
  col:field{ placeholder = "Filter by name or address", text = scan_filter, on_change = function(_, t)
    scan_filter = t or ""
    if list then list:set_items(scan_items()) end
  end, on_submit = function() if list then list:focus() end end }
  list = col:list{ grow = 1, items = scan_items(), on_activate = function(_, i)
    local r = filtered_results[i]
    if r then pages.connect(r) end
  end }
  local function scan(phy)
    local ok, err = ensure_on()
    if not ok then s.status = "Bluetooth: " .. tostring(err) return end
    s.status = "Scanning 5 s" .. (phy == "both" and " (1M + coded)" or "") .. "..."
    local r, e = ble.scan{ ms = 5000, phy = phy }
    if not r then s.status = "Scan failed: " .. tostring(e) return end
    results = r
    local ext = 0
    for _, x in ipairs(r) do if not x.legacy then ext = ext + 1 end end
    s.status = string.format("%d advertisers (%d extended). Enter connects.", #r, ext)
    list:set_items(scan_items())
  end
  col:row{
    ui.button{ "Scan", key = "Ctrl+R", hint = "Ctrl+R", on_press = function() scan("1m") end },
    ui.button{ "Scan 1M + coded", on_press = function() scan("both") end },
  }
  list:focus()
end

-- ---- Device (GATT browser) -------------------------------------------------------------------

local function tree_items()
  rows = {}
  local items = {}
  for _, sv in ipairs(tree or {}) do
    rows[#rows + 1] = { svc = sv }
    items[#items + 1] = "Service " .. sv.uuid .. "\t" .. sv.start .. "-" .. sv.stop
    for _, c in ipairs(sv.chars or {}) do
      rows[#rows + 1] = { chr = c }
      local v = c.value and ("= " .. (printable(c.value) or hexs(c.value))) or ""
      items[#items + 1] = "    " .. c.uuid .. "  " .. v .. "\t" .. c.props_text .. " · " .. c.handle
    end
  end
  return items
end

function pages.connect(r)
  page = 2
  win:find("pages"):select(2)
  if conn then conn:close() conn = nil end
  tree = nil
  s.status = "Connecting to " .. r.addr .. "..."
  rebuild(pages.device)
  local c, err = ble.connect(r.addr, { timeout = 8000, on_disconnect = function(_, reason)
    s.status = "Disconnected (" .. tostring(reason) .. ")"
    conn = nil
  end })
  if not c then s.status = "Couldn't connect: " .. tostring(err) return end
  conn = c
  s.status = "Connected; discovering..."
  local t, e = c:discover()
  if not t then s.status = "Discovery failed: " .. tostring(e) return end
  tree = t
  local info = c:info() or {}
  s.status = string.format("%d services · MTU %d · %s PHY · %.1f ms", #t, info.mtu or 0, info.tx_phy or "?", info.interval_ms or 0)
  rebuild(pages.device)
end

function pages.device(col)
  col:label{ conn and ("Device " .. (conn.addr or "")) or "No device: pick one in Scanner", style = "title" }
  local list
  list = col:list{ grow = 1, items = tree_items(), on_activate = function(_, i)
    local row = rows[i]
    if not (row and row.chr and conn) then return end
    local v, err = conn:read(row.chr)
    row.chr.value = v
    s.status = v and ("Read " .. #v .. " bytes") or ("Read failed: " .. tostring(err))
    list:set_items(tree_items())
    list:select(i)
  end }
  win:on_key("w", function()
    local i = list:selected()
    local row = rows[i or 0]
    if not (row and row.chr and conn) then return end
    local r = ui.dialog{ title = "Write " .. row.chr.uuid, body = "Type hex (01ff) or text in the field, then Write.",
                         buttons = { "Write", "Cancel" } }
    if r ~= 1 then return end
    local text = win:find("wval"):text() or ""
    local data = text:match("^%x+$") and #text % 2 == 0 and text:gsub("%x%x", function(h) return string.char(tonumber(h, 16)) end) or text
    local ok, err = conn:write(row.chr, data)
    s.status = ok and ("Wrote " .. #data .. " bytes") or ("Write failed: " .. tostring(err))
  end)
  win:on_key("n", function()
    local row = rows[list:selected() or 0]
    if not (row and row.chr and conn) then return end
    local ok, err = conn:subscribe(row.chr, function(d)
      row.chr.value = d
      s.status = "Notification " .. (printable(d) or hexs(d))
    end)
    s.status = ok and "Subscribed" or ("Subscribe failed: " .. tostring(err))
  end)
  col:row{ ui.text{ "Value to write:" }, ui.field{ id = "wval", grow = 1, placeholder = "hex or text (W writes)" } }
  col:row{
    ui.button{ "Disconnect", key = "Ctrl+D", hint = "Ctrl+D", on_press = function()
      if conn then conn:close() conn = nil end
      tree = nil
      rebuild(pages.device)
    end },
  }
  col:label{ "Enter reads · W writes · N subscribes", style = "small" }
  list:focus()
end

-- ---- Advertise ---------------------------------------------------------------------------------

local function stop_adv(which)
  if adv[which] then adv[which]:stop() adv[which] = nil end
end

local function demo_on()
  if demo.srv then return true end
  local ok, err = ensure_on()
  if not ok then return nil, err end
  local srv
  srv, err = ble.gatt_server{
    { uuid = DEMO_SVC, chars = {
      { uuid = DEMO_RW, key = "rw", read = true, write = true, value = "hello from tab5", desc = "Read/write" },
      { uuid = DEMO_CNT, key = "count", read = true, notify = true, value = string.pack("<I4", 0), desc = "Counter" },
      { uuid = DEMO_UP, key = "up", read = true, value = "0", on_read = true, desc = "Reads" } } },
    on_write = function(key, data)
      demo.writes = demo.writes + 1
      demo.last = data
      print("BLEEXPLORER write " .. key .. " " .. hexs(data))
      s.status = "The peer wrote " .. (printable(data) or hexs(data))
    end,
    on_read = function(key)
      demo.reads = (demo.reads or 0) + 1
      demo.srv:set("up", tostring(demo.reads))
    end,
    on_subscribe = function(key, _, n) print("BLEEXPLORER subscribe " .. key .. " " .. tostring(n)) end,
  }
  if not srv then return nil, err end
  demo.srv = srv
  local a
  a, err = ble.advertise{ legacy = true, connectable = true, name = "Tab5 Explorer", uuids = { DEMO_SVC },
    on_connect = function(c) print("BLEEXPLORER connected " .. tostring(c.handle)) end,
    on_disconnect = function(_, r) print("BLEEXPLORER disconnected " .. tostring(r)) end }
  if not a then srv:close() demo.srv = nil return nil, err end
  demo.adv = a
  demo.count = 0
  demo.timer = timer.every(1000, function()
    demo.count = demo.count + 1
    demo.srv:notify("count", string.pack("<I4", demo.count))
  end)
  hold(true)
  print("BLEEXPLORER demo on")
  return true
end

local function demo_off()
  if demo.timer then timer.cancel(demo.timer) demo.timer = nil end
  if demo.adv then demo.adv:stop() demo.adv = nil end
  if demo.srv then demo.srv:close() demo.srv = nil end
  print("BLEEXPLORER demo off")
end

-- An extended advertisement a scanner can tell apart: 150 bytes of manufacturer data (company
-- 0x02E5) starting "TB5X", more than a legacy PDU can carry.
local function ext_payload()
  local t = { "TB5X" }
  for i = 1, 146 do t[#t + 1] = string.char(i % 256) end
  return table.concat(t)
end

local function ext_on(kind)
  local ok, err = ensure_on()
  if not ok then return nil, err end
  stop_adv("ext")
  local o
  if kind == "periodic" then
    o = { name = "Tab5 periodic", mfr = { company = 0x02E5, data = "TB5P" }, secondary_phy = "2m",
          periodic = { interval = 100, data = ble.build{ flags = false, mfr = { company = 0x02E5, data = "TB5 periodic data" } } } }
  elseif kind == "coded" then
    o = { name = "Tab5 long range", mfr = { company = 0x02E5, data = "TB5C" }, phy = "coded" }
  else
    o = { name = "Tab5 ext", mfr = { company = 0x02E5, data = ext_payload() }, secondary_phy = "2m" }
  end
  local a
  a, err = ble.advertise(o)
  if not a then return nil, err end
  adv.ext, adv.kind = a, kind or "ext"
  hold(true)
  print("BLEEXPLORER ext on " .. adv.kind)
  return true
end

function pages.advertise(col)
  col:label{ "Advertise", style = "title" }
  local st = ble.status()
  col:label{ string.format("The controller has %s advertising sets (%d in use)%s.", tostring(st.adv_sets),
    st.adv_sets_used or 0, st.needs_c6 and (" · more need C6 firmware " .. st.needs_c6) or ""), style = "dim", wrap = true }
  local function report(ok, err, what)
    s.status = ok and (what .. ": advertising") or (what .. ": " .. tostring(err))
    rebuild(pages.advertise)
  end
  col:list{ grow = 1, items = {
      "Extended (150 B of data, 2M)\t" .. (adv.ext and adv.kind == "ext" and "on" or ""),
      "Extended, coded PHY (long range)\t" .. (adv.ext and adv.kind == "coded" and "on" or ""),
      "Periodic advertising\t" .. (adv.ext and adv.kind == "periodic" and "on" or ""),
      "iBeacon (legacy)\t" .. (adv.other and adv.kind_other == "ibeacon" and "on" or ""),
      "Eddystone-URL (legacy)\t" .. (adv.other and adv.kind_other == "eddy" and "on" or ""),
      "Demo GATT server \"Tab5 Explorer\"\t" .. (demo.srv and ("on · " .. demo.writes .. " writes") or ""),
      "Stop all",
    }, on_activate = function(_, i)
      if i <= 3 then
        local kind = ({ "ext", "coded", "periodic" })[i]
        if adv.ext and adv.kind == kind then stop_adv("ext") return report(true, nil, "stopped") end
        local ok, err = ext_on(kind)
        report(ok, err, kind)
      elseif i == 4 or i == 5 then
        local k = i == 4 and "ibeacon" or "eddy"
        if adv.other and adv.kind_other == k then stop_adv("other") return report(true, nil, "stopped") end
        stop_adv("other")
        local ok, err = ensure_on()
        local a
        if ok then
          if k == "ibeacon" then
            a, err = ble.beacon.start("ibeacon", { uuid = DEMO_SVC, major = 1, minor = 2 })
          else
            a, err = ble.beacon.start("eddystone_url", { url = "https://github.com" })
          end
        end
        adv.other, adv.kind_other = a, k
        report(a, err, k)
      elseif i == 6 then
        if demo.srv then demo_off() return report(true, nil, "demo stopped") end
        local ok, err = demo_on()
        report(ok, err, "demo server")
      else
        stop_adv("ext") stop_adv("other") demo_off()
        hold(false)
        report(true, nil, "all stopped")
      end
    end }:focus()
end

-- ---- HID tester -------------------------------------------------------------------------------------

function pages.hid(col)
  col:label{ "HID tester", style = "title" }
  local st = ble.hid and hid and hid:status() or nil
  col:label{ "Pair \"Tab5 Explorer HID\" from the computer, then send test input.", style = "dim", wrap = true }
  local info = col:label{ "", wrap = true }
  local function refresh()
    if not hid then info:set_text("Off") return end
    local h = hid:status()
    info:set_text(string.format("%s%s · host %s · reports %d · dropped %d · hosts bonded %d",
      h.connected and (h.encrypted and "Connected, paired" or "Connected, pairing") or (h.advertising and "Advertising" or "Waiting"),
      h.boot_protocol and " (boot protocol)" or "", h.peer ~= "" and h.peer or "-", h.reports, h.dropped, h.hosts))
  end
  refresh()
  col:list{ grow = 1, items = {
      hid and "Stop" or "Start the HID device",
      "Type \"Hello from the Tab5\"",
      "Move the pointer in a square",
      "Click",
      "Play / pause",
      "Next host (switch)",
    }, on_activate = function(_, i)
      if i == 1 then
        if hid then hid:stop() hid = nil hold(false)
        else
          local ok, err = ensure_on()
          if ok then hid, err = ble.hid{ name = "Tab5 Explorer HID" } end
          if not hid then s.status = "HID: " .. tostring(err) else hold(true) end
        end
        rebuild(pages.hid)
        return
      end
      if not hid then s.status = "Start the HID device first" return end
      local ok, err
      if i == 2 then ok, err = hid:type("Hello from the Tab5\n")
      elseif i == 3 then ok, err = hid:macro({ { move = { 120, 0 } }, { delay = 100 }, { move = { 0, 120 } }, { delay = 100 },
                                                 { move = { -120, 0 } }, { delay = 100 }, { move = { 0, -120 } } })
      elseif i == 4 then ok, err = hid:click()
      elseif i == 5 then ok, err = hid:media("play")
      elseif i == 6 then
        local hosts = hid:hosts()
        local sel = -1
        for _, h in ipairs(hosts) do if h.selected then sel = h.index end end
        local nxt = #hosts > 0 and ((sel + 1) % #hosts) or -1
        ok, err = hid:select(nxt)
        s.status = "Host " .. tostring(nxt) .. " of " .. #hosts
      end
      if not ok then s.status = "Failed: " .. tostring(err) end
      refresh()
    end }:focus()
  page_timer = timer.every(1000, function() if page == 4 then refresh() end end)
end

-- ---- Capture -------------------------------------------------------------------------------------

function pages.capture(col)
  col:label{ "Capture (btsnoop)", style = "title" }
  local dev = settings.devmode()
  col:label{ dev and "Every HCI frame between the Tab5 and its Bluetooth controller goes to a .btsnoop file Wireshark opens."
             or "Needs developer mode (Settings > Developer).", style = "dim", wrap = true }
  local info = col:label{ "" }
  local function refresh()
    if not dev then return end
    local ok, c = pcall(ble.capture.status)
    if ok and c then
      info:set_text(c.on and string.format("Capturing to %s: %d frames, %d bytes", c.path, c.frames, c.written)
                    or (c.path ~= "" and string.format("Last: %s (%d frames, %d bytes)", c.path, c.frames, c.written) or "Off"))
    end
  end
  refresh()
  if dev then
    col:button{ "Start / stop", key = "Ctrl+B", hint = "Ctrl+B", on_press = function()
      local ok, c = pcall(ble.capture.status)
      if ok and c and c.on then ble.capture.stop()
      else
        local path = "sd:/capture/ble-" .. os.date("%Y%m%d-%H%M%S") .. ".btsnoop"
        local r, err = ble.capture.start(path)
        if not r then s.status = "Capture: " .. tostring(err) end
      end
      refresh()
    end }:focus()
    page_timer = timer.every(1000, function() if page == 5 then refresh() end end)
  end
end

-- ---- window ---------------------------------------------------------------------------------------

local builders = { pages.scanner, pages.device, pages.advertise, pages.hid, pages.capture }

local function show(i)
  page = i
  s.status = ""
  rebuild(builders[i])
end

win = ui.window{ title = "BLE Explorer",
  ui.split{ id = "split", ratio = 0.22,
    ui.list{ id = "pages", items = PAGES, on_select = function(_, i) show(i) end },
    ui.column{ grow = 1 },
  },
}
split = win:find("split")
for i, name in ipairs(PAGES) do
  win:command{ id = "page" .. i, title = "BLE Explorer: " .. name, keys = "Ctrl+" .. i, fn = function()
    win:find("pages"):select(i)
    show(i)
  end }
end

-- ---- self-check (≤ 1 min; needs no peer) -------------------------------------------------------

local function selfcheck()
  local sc = require("tb.selfcheck").new()
  local was_on = settings.ble().on
  local ok, err = ensure_on()
  sc:check("ble_on", ok, ok and "" or tostring(err))
  if not ok then return sc:done() end
  local st = ble.status()
  sc:check("controller", st.adv_sets ~= nil and st.adv_sets >= 1 and st.ext_adv,
           string.format("%d advertising sets, ext %s, periodic %s, coded %s, max data %d B, features %s",
                         st.adv_sets, tostring(st.ext_adv), tostring(st.periodic), tostring(st.phy_coded),
                         st.max_adv_len, st.le_features))
  -- AD building, parsing and beacons (no radio)
  local d = ble.build{ name = "x", uuids = { "180f", DEMO_SVC }, mfr = { company = 0x02E5, data = "ab" } }
  local f = ble.parse(d)
  local ib = ble.parse(ble.beacon.ibeacon{ uuid = DEMO_SVC, major = 7, minor = 9, power = -60 }).ibeacon
  local eu = ble.parse(ble.beacon.eddystone_url{ url = "https://github.com/x" }).eddystone
  local ei = ble.parse(ble.beacon.eddystone_uid{ namespace = "00112233445566778899", instance = "aabbccddeeff" }).eddystone
  sc:check("ad_format", f.name == "x" and f.uuids[1] == "180f" and f.uuids[2] == DEMO_SVC and f.mfr[0x02E5] == "ab"
           and ib and ib.uuid == DEMO_SVC and ib.major == 7 and ib.minor == 9 and ib.power == -60
           and eu and eu.url == "https://github.com/x" and ei and ei.instance == "aabbccddeeff",
           "build/parse, iBeacon, Eddystone UID/URL round trips")
  local midi = ble.midi_parse(string.char(0x80, 0x81, 0x90, 60, 100, 0x82, 0x80, 60, 0))
  sc:check("midi_parse", #midi == 2 and midi[1] == string.char(0x90, 60, 100) and midi[2]:byte(1) == 0x80, #midi .. " messages")
  -- scanning
  local t0 = timer.now()
  local r, e = ble.scan{ ms = 3000 }
  sc:check("scan", r ~= nil, r and string.format("%d advertisers in %d ms", #r, timer.now() - t0) or tostring(e))
  -- GATT client: only against a test peer that says so ("SimSensor" in the simulator; on the
  -- device a bench board advertising "Tab5 Test Peer"). Never against strangers' devices.
  local peer
  for _, x in ipairs(r or {}) do
    if x.connectable and (x.name == "SimSensor" or x.name == "Tab5 Test Peer") then peer = x end
  end
  if peer then
    local c, ce = ble.connect(peer.addr, { timeout = 8000 })
    if c then
      local tree = c:discover() or {}
      local batt = c:find("180f", "2a19")
      local lvl = batt and c:read(batt)
      local got
      if batt then c:subscribe(batt, function(d) got = d end) end
      for _ = 1, 20 do if got then break end timer.sleep(50) end
      local custom
      for _, sv in ipairs(tree) do for _, ch in ipairs(sv.chars) do if #ch.uuid > 8 and ch.props & 8 ~= 0 then custom = ch end end end
      local wok = custom and c:write(custom, "written by tab5")
      local back = custom and c:read(custom)
      sc:check("gatt_client", #tree >= 2 and lvl and #lvl == 1 and got and back == "written by tab5",
               string.format("%d services, battery %s, notify %s, write/read back %s", #tree, lvl and lvl:byte() or "?",
                             got and got:byte() or "none", tostring(back)))
      c:close()
    else
      sc:fail("gatt_client", "connect: " .. tostring(ce))
    end
  else
    sc:skip("gatt_client", "no test peer advertising (\"Tab5 Test Peer\": the bench board)")
  end
  local r2 = st.phy_coded and ble.scan{ ms = 2000, phy = "both" }
  sc:check("scan_coded", not st.phy_coded or r2 ~= nil, r2 and (#r2 .. " advertisers on 1M + coded") or "no coded PHY")
  -- advertising: as many sets as the controller has, then a clean refusal
  local used0 = ble.status().adv_sets_used or 0
  local sets, why = {}, nil
  for i = 1, (st.adv_sets or 1) + 1 do
    local a, er
    if i == 1 then a, er = ble.advertise{ name = "Tab5 ext", mfr = { company = 0x02E5, data = ext_payload() }, secondary_phy = "2m" }
    elseif i == 2 then a, er = ble.beacon.start("ibeacon", { uuid = DEMO_SVC, major = 1, minor = 2 })
    else a, er = ble.advertise{ legacy = true, name = "Tab5 extra" } end
    if a then sets[#sets + 1] = a else why = er break end
  end
  local free = (st.adv_sets or 1) - used0
  sc:check("adv_sets", #sets == math.max(free, 0) and (why or ""):find("no free advertising set") ~= nil,
           string.format("%d started (%d free), then: %s", #sets, free, tostring(why)))
  for _, a in ipairs(sets) do a:stop() end
  local pa, pe = ble.advertise{ name = "Tab5 periodic", secondary_phy = "2m",
                                periodic = { interval = 100, data = "\5\255\229\2TB" } }
  sc:check("periodic", pa ~= nil or not st.periodic, pa and "periodic advertising on" or tostring(pe))
  if pa then pa:stop() end
  local ca, ce = st.phy_coded and ble.advertise{ name = "Tab5 coded", phy = "coded" }
  sc:check("coded_adv", ca or not st.phy_coded, ca and "coded-PHY advertising on" or tostring(ce))
  if ca then ca:stop() end
  -- GATT server
  local okd, ed = demo_on()
  sc:check("gatt_server", okd and demo.srv:get("rw") == "hello from tab5", okd and "demo server + \"Tab5 Explorer\" advertising" or tostring(ed))
  if okd then
    demo.srv:set("rw", "changed")
    sc:check("gatt_set", demo.srv:get("rw") == "changed", "value cache")
    local dup, de = ble.gatt_server{ { uuid = DEMO_SVC, chars = { { uuid = DEMO_RW } } } }
    sc:check("gatt_dup", dup == nil and tostring(de):find("UUID") ~= nil, tostring(de))
    sc:check("gatt_notify", (demo.srv:notify("count", string.pack("<I4", 1))) == 0, "no subscribers: 0 sent")
    demo.srv:set("rw", "hello from tab5")
    demo_off()
  end
  -- Nordic UART and MIDI (each a server + a set)
  local u, ue = ble.uart{ name = "Tab5 UART" }
  sc:check("nus", u ~= nil, u and "Nordic UART service up" or tostring(ue))
  if u then u:close() end
  local m, me = ble.midi{ name = "Tab5 MIDI" }
  sc:check("midi", m ~= nil, m and "BLE-MIDI service up" or tostring(me))
  if m then m:close() end
  -- HID device
  local hs = ble.hid and require("tb._ble").hid_status()
  if hs and hs.on and not hs.mine then
    sc:skip("hid", "in use by " .. (hs.bridge and "Keyboard Bridge" or "another app"))
  else
    local h, he = ble.hid{ name = "Tab5 Explorer HID" }
    local adv_ok = false
    if h then
      for _ = 1, 20 do
        if h:status().advertising then adv_ok = true break end
        timer.sleep(100)
      end
      local st2 = h:status()
      if st2.connected and st2.encrypted then
        sc:pass("hid_host", "connected to " .. st2.peer)
      else
        sc:skip("hid_host", "no paired host connected (pair \"Tab5 Explorer HID\" to test typing)")
      end
      h:stop()
    end
    sc:check("hid", h ~= nil and adv_ok, h and "advertising as \"Tab5 Explorer HID\"" or tostring(he))
  end
  -- raw HCI and capture need developer mode and a prompt: the HIL script tests them on the console.
  sc:skip("hci", "developer-only (ble.hci); covered by tools/hil/m8_ble_check.py")
  local left = 0
  for _, a in ipairs(ble.adv_sets()) do if a.mine then left = left + 1 end end
  sc:check("clean", left == 0, left .. " advertising sets left")
  if not was_on then settings.ble_enable(false) end
  show(page)
  return sc:done()
end

function on_command(id)
  if id == "selfcheck" then selfcheck()
  elseif id == "demo_on" then
    local ok, err = demo_on()
    print("BLEEXPLORER demo_on " .. (ok and "ok" or tostring(err)))
  elseif id == "demo_off" then demo_off()
  elseif id == "ext_on" then
    local ok, err = ext_on("ext")
    print("BLEEXPLORER ext_on " .. (ok and "ok" or tostring(err)))
  elseif id == "ext_off" then stop_adv("ext") print("BLEEXPLORER ext off") end
end

show(1)
win:find("pages"):focus()
