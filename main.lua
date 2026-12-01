-- BLE Explorer (M8). Pages on the left (Ctrl+1..5), the page on the right:
--   Scanner    Ctrl+R scans live for 10 s (Ctrl+L: 1M + coded PHY); Enter connects
--              to a connectable advertiser, or shows a non-connectable one's data
--   Device     the connected device's GATT tree; Enter reads, W writes the field's
--              value (hex or text), N subscribes / unsubscribes, Ctrl+D disconnects
--   Advertise  extended / legacy / periodic / iBeacon / Eddystone-URL, and a demo GATT server
--   HID        the Tab5 as a keyboard + mouse: type a test line, move the pointer, media keys
--   Capture    btsnoop capture of every HCI frame (developer mode); Ctrl+O shows it in Files
-- A narrow window (split pane, overlay) hides the page list: the pane shows the
-- list of pages, Enter opens one, Esc goes back.
local ui       = require "tb.ui"
local ble      = require "tb.ble"
local timer    = require "tb.timer"
local settings = require "tb.settings"
local power    = require "tb.power"
local fs       = require "tb.fs"
local apps     = require "tb.apps"

local PAGES = { "Scanner", "Device", "Advertise", "HID", "Capture" }
local DEMO_SVC = "5ab50001-7ab5-4e0b-9c1e-1a2b3c4d5e6f"
local DEMO_RW  = "5ab50002-7ab5-4e0b-9c1e-1a2b3c4d5e6f"
local DEMO_CNT = "5ab50003-7ab5-4e0b-9c1e-1a2b3c4d5e6f"
local DEMO_UP  = "5ab50004-7ab5-4e0b-9c1e-1a2b3c4d5e6f"
local COMPACT_PX = 720

local s = ui.state{ status = "" }
local win, split, detail
local page = 1
local compact, at_home = false, false
local win_w = 1280
local conn, tree, rows = nil, nil, {}
local peer = nil              -- the advertiser we connected to (name, addr)
local demo = { srv = nil, adv = nil, count = 0, timer = nil, writes = 0, last = "" }
local adv = { ext = nil, other = nil, kind = "" }
local hid
local lock
local capture_path            -- app path of the last btsnoop file

local function hexs(b)
  return (b:gsub(".", function(c) return string.format("%02x", c:byte()) end))
end

local function printable(b)
  if b:match("^[%g ]*$") then return b end
  return nil
end

local function status(text)
  if s.status ~= text then s.status = text end
end

local function ensure_on()
  local st = ble.status()
  if st.mode == "on" then return true end
  status("Turning Bluetooth on…")
  local ok, err = ble.enable(true)
  for _ = 1, 30 do
    if ble.status().mode == "on" then break end
    timer.sleep(100)
  end
  status("")
  if ble.status().mode ~= "on" then return nil, err or "Bluetooth didn't start" end
  return true
end

local function hold(on)
  if on and not lock then lock = power.lock("net")
  elseif not on and lock then power.unlock(lock) lock = nil end
end

local function size(n)
  if n >= 1048576 then return string.format("%.1f MB", n / 1048576) end
  if n >= 1024 then return string.format("%.1f KB", n / 1024) end
  return n .. " B"
end

-- Names for the UUIDs a GATT tree always shows.
local UUID_NAMES = {
  ["1800"] = "Generic Access", ["1801"] = "Generic Attribute", ["180a"] = "Device Information",
  ["180f"] = "Battery", ["1812"] = "Human Interface Device", ["180d"] = "Heart Rate",
  ["2a00"] = "Device Name", ["2a01"] = "Appearance", ["2a04"] = "Connection Parameters",
  ["2a05"] = "Service Changed", ["2a19"] = "Battery Level", ["2a24"] = "Model Number",
  ["2a25"] = "Serial Number", ["2a26"] = "Firmware Revision", ["2a29"] = "Manufacturer Name",
  ["2a37"] = "Heart Rate Measurement", ["2a4d"] = "Report",
  ["6e400001-b5a3-f393-e0a9-e50e24dcca9e"] = "Nordic UART",
  [DEMO_SVC] = "Tab5 demo", [DEMO_RW] = "Read/write", [DEMO_CNT] = "Counter", [DEMO_UP] = "Reads",
}
local function short_uuid(u)
  u = u:lower()
  return #u > 8 and (u:sub(1, 8) .. "…") or u
end
local function uuid_name(u) return UUID_NAMES[u:lower()] end

local show_home, show        -- forward: the window section below

-- Rebuild the right pane: page content, then the status line.
local tick                    -- the page's refresh timer (cancelled on suspend)
local tick_fn
local function set_tick(ms, fn)
  if tick then timer.cancel(tick) tick = nil end
  tick_fn = fn and { ms, fn } or nil
  if fn then tick = timer.every(ms, fn) end
end

local function rebuild(build)
  set_tick(nil)
  if detail then detail:delete() end
  detail = split.right:column{ grow = 1 }
  if compact then
    detail:row{}:button{ "All pages", hint = "Esc", on_press = function() show_home() end }
  end
  build(detail)
  detail:label{ s.bind.status, style = "small" }
end

local pages = {}

-- ---- Scanner -------------------------------------------------------------------------------
-- A live scan (ble.watch): adverts update a table by address; the list is
-- redrawn at most 4 times a second, and only when its text changed. Order stays
-- as found while scanning (the cursor doesn't jump), by signal once it ends.

local scan = { on = false, phy = "1m", by = {}, order = {}, dirty = false, timer = nil, done = false }
local scan_filter = ""
local shown = {}              -- the advertisers behind the list's rows
local last_items = ""
local scan_list, scan_btn     -- the Scanner page's list and Scan button, while shown

local function scan_label()
  if scan_btn and not scan_btn._dead then scan_btn:set_text(scan.on and "Stop" or "Scan") end
end

local function kind_of(r)
  if r.legacy then return "legacy" end
  return "ext " .. r.phy .. (r.secondary_phy and ("/" .. r.secondary_phy) or "")
end

local function name_of(r)
  return r.name or (r.fields.ibeacon and "iBeacon") or (r.fields.eddystone and ("Eddystone " .. r.fields.eddystone.type))
end

local scan_empty = ""

local function scan_items()
  local items = {}
  shown = {}
  local q = scan_filter:lower()
  for _, r in ipairs(scan.order) do
    local name = name_of(r)
    if q == "" or (name or ""):lower():find(q, 1, true) or r.addr:lower():find(q, 1, true) then
      shown[#shown + 1] = r
      local label = name or r.addr
      if name and win_w >= 1000 then label = name .. "  ·  " .. r.addr end
      items[#items + 1] = string.format("%s\t%d dBm · %s%s", label, r.rssi, kind_of(r),
        compact and "" or (r.connectable and " · conn" or ""))
    end
  end
  -- No rows: the list's empty-state text says why (not a fake, selectable row).
  if q ~= "" and #scan.order > 0 then scan_empty = "Nothing matches \"" .. scan_filter .. "\""
  elseif scan.on then scan_empty = "No devices found yet — scanning…"
  elseif scan.done then scan_empty = "No advertisers found. Ctrl+R scans again."
  else scan_empty = "No scan yet. Press Ctrl+R to scan." end
  return items
end

local function scan_status()
  local ext = 0
  for _, r in ipairs(scan.order) do if not r.legacy then ext = ext + 1 end end
  local n = #scan.order
  if scan.on and n == 0 then return "Scanning…" end
  return string.format("%s%d found (%d extended)%s", scan.on and "Scanning… " or "", n, ext,
                       (scan.on or compact) and "" or " · Enter connects")
end

local function flush()
  if not scan_list or scan_list._dead then return end
  local items = scan_items()
  local key = table.concat(items, "\n")
  if key ~= last_items then
    last_items = key
    scan_list:set_items(items)
  end
  if scan_empty ~= scan_list._empty then scan_list._empty = scan_empty; scan_list:set_empty(scan_empty) end
  if page == 1 and (scan.on or scan.done) then status(scan_status()) end
end

local function stop_scan(quiet)
  if scan.timer then timer.cancel(scan.timer) scan.timer = nil end
  if not scan.on then return end
  scan.on = false
  pcall(ble.unwatch)
  if not quiet then scan.done = true end
  scan_label()
end

local function scan_ended()
  stop_scan()
  table.sort(scan.order, function(a, b) return a.rssi > b.rssi end)
  local sel = scan_list and not scan_list._dead and shown[scan_list:selected() or 0]
  flush()
  if sel then
    for i, r in ipairs(shown) do if r == sel then scan_list:select(i) break end end
  end
end

local function start_scan(phy)
  if scan.on then stop_scan() status(scan_status()) return end
  if conn then status("Disconnect first (Ctrl+D): the radio can't scan while connected") return end
  local ok, err = ensure_on()
  if not ok then status("Bluetooth: " .. tostring(err)) return end
  scan.by, scan.order, scan.done, scan.phy = {}, {}, false, phy or "1m"
  local w, e = ble.watch({ ms = 10000, phy = scan.phy, every = 500 }, function(a)
    if a == nil then scan_ended() return end
    local old = scan.by[a.addr]
    if old then
      a.name = a.name or old.name                -- the name may come in the scan response only
      for k, v in pairs(a) do old[k] = v end
    else
      scan.by[a.addr] = a
      scan.order[#scan.order + 1] = a
    end
    scan.dirty = true
  end)
  if not w then status("Scan failed: " .. tostring(e)) return end
  scan.on = true
  scan_label()
  scan.timer = timer.every(250, function()
    if scan.dirty then scan.dirty = false flush() end
  end)
  flush()
end

local function adv_details(r)
  local f = r.fields or {}
  local lines = {
    string.format("%s · %d dBm%s", r.addr, r.rssi, r.tx_power and string.format(" · TX %d dBm", r.tx_power) or ""),
    string.format("%s · %s%s%s", r.legacy and "Legacy" or ("Extended, " .. kind_of(r):sub(5)),
      r.connectable and "connectable" or "not connectable", r.scannable and " · scannable" or "",
      r.periodic_interval_ms and string.format(" · periodic %.1f ms", r.periodic_interval_ms) or ""),
  }
  if f.ibeacon then
    lines[#lines + 1] = string.format("iBeacon %s · major %d · minor %d", f.ibeacon.uuid, f.ibeacon.major, f.ibeacon.minor)
  end
  if f.eddystone and f.eddystone.url then lines[#lines + 1] = "Eddystone URL " .. f.eddystone.url end
  local d = r.data or ""
  lines[#lines + 1] = string.format("Data (%d B): %s%s", #d, hexs(d:sub(1, 48)), #d > 48 and "…" or "")
  ui.dialog(name_of(r) or "Advertiser", table.concat(lines, "\n"), { "OK" })
end

function pages.scanner(col)
  col:label{ "Scanner", style = "title" }
  if not compact then
    local st = ble.status()
    col:label{ string.format("Bluetooth %s · %s advertising sets · %s · %d B max data", st.mode,
      tostring(st.adv_sets or "?"), st.phy_coded and "coded PHY" or "no coded PHY", st.max_adv_len or 0),
      style = "dim", wrap = true }
  end
  col:field{ placeholder = "Filter by name or address", text = scan_filter, on_change = function(_, t)
    scan_filter = t or ""
    flush()
  end, on_submit = function() if scan_list then scan_list:focus() end end }
  last_items = ""
  local first = scan_items()
  scan_list = col:list{ grow = 1, items = first, empty = scan_empty, on_activate = function(_, i)
    local r = shown[i]
    if not r then return end
    if r.connectable then pages.connect(r) else adv_details(r) end
  end }
  scan_list._empty = scan_empty
  last_items = table.concat(first, "\n")
  local row = col:row{}
  scan_btn = row:button{ scan.on and "Stop" or "Scan", hint = "Ctrl+R", on_press = function() start_scan("1m") end }
  row:button{ "Long range scan", hint = "Ctrl+L", on_press = function() start_scan("both") end }
  if scan.on or scan.done then status(scan_status()) end
  scan_list:focus()
  col.primary = scan_list
end

-- ---- Device (GATT browser) -------------------------------------------------------------------

local dev = {}                -- the Device page's widgets, while it is shown

local function value_text(v)
  if not v then return "" end
  if #v == 1 then return string.format("%d (0x%02x)", v:byte(), v:byte()) end
  local p = printable(v)
  if p then return "\"" .. (#p > 24 and p:sub(1, 24) .. "…" or p) .. "\"" end
  return #v > 12 and (hexs(v:sub(1, 12)) .. "…") or hexs(v)
end

local function tree_items()
  rows = {}
  local items = {}
  for _, sv in ipairs(tree or {}) do
    rows[#rows + 1] = { svc = sv }
    items[#items + 1] = (uuid_name(sv.uuid) or "Service") .. "\t" .. short_uuid(sv.uuid) ..
                        (compact and "" or string.format(" · %d–%d", sv.start, sv.stop))
    for _, c in ipairs(sv.chars or {}) do
      rows[#rows + 1] = { chr = c }
      local v = c.value and (" = " .. value_text(c.value)) or ""
      items[#items + 1] = "    " .. (uuid_name(c.uuid) or short_uuid(c.uuid)) .. v .. "\t" ..
                          (c.subscribed and "subscribed · " or "") .. c.props_text
    end
  end
  if #items == 0 then
    items[1] = conn and "Discovering services…" or "Not connected — pick a device in Scanner"
  end
  return items
end

local function refresh_tree()
  if not (dev.list and not dev.list._dead) then return end
  local sel = dev.list:selected()
  dev.list:set_items(tree_items())
  if sel then dev.list:select(sel) end
end

local function selected_chr()
  if page ~= 2 or not (dev.list and not dev.list._dead) then return nil end
  local row = rows[dev.list:selected() or 0]
  if not (row and row.chr and conn) then
    status(conn and "Pick a characteristic first" or "Not connected")
    return nil
  end
  return row.chr
end

local function read_chr()
  local chr = selected_chr()
  if not chr then return end
  local v, err = conn:read(chr)
  if v then chr.value = v end
  status(v and string.format("Read %d byte%s from %s", #v, #v == 1 and "" or "s", short_uuid(chr.uuid))
         or ("Read failed: " .. tostring(err)))
  refresh_tree()
end

local function write_chr()
  local chr = selected_chr()
  if not chr then return end
  local text = dev.field and not dev.field._dead and dev.field:text() or ""
  if text == "" then
    status("Type a value (hex like 01ff, or text), then W")
    if dev.field then dev.field:focus() end
    return
  end
  local data = text
  if text:match("^%x+$") and #text % 2 == 0 then
    data = text:gsub("%x%x", function(h) return string.char(tonumber(h, 16)) end)
  end
  local ok, err = conn:write(chr, data)
  status(ok and string.format("Wrote %d byte%s to %s", #data, #data == 1 and "" or "s", short_uuid(chr.uuid))
         or ("Write failed: " .. tostring(err)))
end

local notify_timer, notify_dirty
local function toggle_sub()
  local chr = selected_chr()
  if not chr then return end
  if chr.subscribed then
    conn:unsubscribe(chr)
    chr.subscribed = false
    status("Unsubscribed from " .. short_uuid(chr.uuid))
    refresh_tree()
    return
  end
  local ok, err = conn:subscribe(chr, function(d)
    chr.value = d
    notify_dirty = chr
  end)
  if ok then chr.subscribed = true end
  status(ok and ("Subscribed to " .. short_uuid(chr.uuid)) or ("Subscribe failed: " .. tostring(err)))
  refresh_tree()
  -- Notifications can come fast: show them at most 4 times a second.
  if ok and not notify_timer then
    notify_timer = timer.every(250, function()
      if notify_dirty and page == 2 then
        status("Notification from " .. short_uuid(notify_dirty.uuid) .. ": " .. value_text(notify_dirty.value))
        notify_dirty = nil
        refresh_tree()
      end
    end)
  end
end

local function disconnect()
  if notify_timer then timer.cancel(notify_timer) notify_timer = nil end
  if conn then conn:close() conn = nil end
  tree = nil
  if page == 2 then rebuild(pages.device) end
  status("Disconnected")
end

function pages.connect(r)
  stop_scan(true)
  page = 2
  peer = { addr = r.addr, name = name_of(r) }
  if not compact then win:find("pages"):select(2) end
  at_home = false
  if conn then conn:close() conn = nil end
  tree = nil
  rebuild(pages.device)
  status("Connecting to " .. (peer.name or r.addr) .. "…")
  local c, err = ble.connect(r.addr, { timeout = 8000, on_disconnect = function(_, reason)
    status("Disconnected (reason " .. tostring(reason) .. ")")
    conn = nil
    if notify_timer then timer.cancel(notify_timer) notify_timer = nil end
  end })
  if not c then status("Couldn't connect: " .. tostring(err)) return end
  conn = c
  status("Connected · discovering services…")
  local t, e = c:discover()
  if not t then status("Discovery failed: " .. tostring(e)) return end
  tree = t
  if page == 2 then rebuild(pages.device) end
  local info = c:info() or {}
  status(string.format("%d services · MTU %d · %s PHY · %.1f ms", #t, info.mtu or 0, info.tx_phy or "?",
                       info.interval_ms or 0))
end

function pages.device(col)
  col:label{ conn and peer and (peer.name or "Device") or "Device", style = "title" }
  if conn and peer and peer.name and not compact then col:label{ peer.addr, style = "dim" } end
  dev.list = col:list{ grow = 1, items = tree_items(), on_activate = function() read_chr() end }
  dev.field = nil
  if conn then
    dev.field = col:field{ placeholder = "Value to write: hex (01ff) or text",
                           on_submit = function() write_chr() end }
    -- Narrow: Enter reads and Ctrl+D disconnects; the two others stay on one row.
    local row = col:row{}
    if not compact then row:button{ "Read", hint = "Enter", on_press = read_chr } end
    row:button{ "Write", hint = "W", on_press = write_chr }
    row:button{ "Subscribe", hint = "N", on_press = toggle_sub }
    if not compact then row:button{ "Disconnect", hint = "Ctrl+D", on_press = disconnect } end
  end
  dev.list:focus()
  col.primary = dev.list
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
  col:label{ string.format("%s advertising sets, %d in use%s", tostring(st.adv_sets or "?"), st.adv_sets_used or 0,
    (st.needs_c6 and not compact) and (" · more need C6 firmware " .. st.needs_c6) or ""), style = "dim", wrap = true }
  local function report(ok, err, what)
    status(ok and what or (what .. ": " .. tostring(err)))
    rebuild(pages.advertise)
  end
  local function on(b) return b and "on" or "" end
  local list = col:list{ grow = 1, items = {
      "Extended (150 B of data, 2M PHY)\t" .. on(adv.ext and adv.kind == "ext"),
      "Extended, coded PHY (long range)\t" .. on(adv.ext and adv.kind == "coded"),
      "Periodic advertising\t" .. on(adv.ext and adv.kind == "periodic"),
      "iBeacon (legacy)\t" .. on(adv.other and adv.kind_other == "ibeacon"),
      "Eddystone-URL (legacy)\t" .. on(adv.other and adv.kind_other == "eddy"),
      "Demo GATT server \"Tab5 Explorer\"\t" .. (demo.srv and ("on · " .. demo.writes .. " writes") or ""),
      "Stop all",
    }, on_activate = function(_, i)
      local names = { "Extended", "Coded PHY", "Periodic", "iBeacon", "Eddystone-URL" }
      if i <= 3 then
        local kind = ({ "ext", "coded", "periodic" })[i]
        if adv.ext and adv.kind == kind then stop_adv("ext") return report(true, nil, names[i] .. " stopped") end
        local ok, err = ext_on(kind)
        report(ok, err, names[i] .. (ok and " advertising" or ""))
      elseif i == 4 or i == 5 then
        local k = i == 4 and "ibeacon" or "eddy"
        if adv.other and adv.kind_other == k then stop_adv("other") return report(true, nil, names[i] .. " stopped") end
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
        if a then hold(true) end
        report(a, err, names[i] .. (a and " advertising" or ""))
      elseif i == 6 then
        if demo.srv then demo_off() return report(true, nil, "Demo server stopped") end
        local ok, err = demo_on()
        report(ok, err, ok and "Demo server up, advertising \"Tab5 Explorer\"" or "Demo server")
      else
        stop_adv("ext") stop_adv("other") demo_off()
        hold(false)
        report(true, nil, "Everything stopped")
      end
    end }
  list:focus()
  col.primary = list
end

-- ---- HID tester -------------------------------------------------------------------------------------

function pages.hid(col)
  col:label{ "HID tester", style = "title" }
  col:label{ "Pair \"Tab5 Explorer HID\" from the computer, then send test input.", style = "dim", wrap = true }
  local info = col:label{ "", wrap = true }
  local last
  local function refresh()
    local t
    if not hid then t = "Off — Enter on the first line starts it"
    else
      local h = hid:status()
      t = string.format("%s%s · host %s · %d reports · %d dropped · %d bonded",
        h.connected and (h.encrypted and "Connected, paired" or "Connected, pairing…") or (h.advertising and "Advertising" or "Waiting"),
        h.boot_protocol and " (boot protocol)" or "", h.peer ~= "" and h.peer or "none", h.reports, h.dropped, h.hosts)
    end
    if t ~= last then last = t info:set_text(t) end
  end
  refresh()
  local list = col:list{ grow = 1, items = {
      hid and "Stop the HID device" or "Start the HID device",
      "Type \"Hello from the Tab5\"",
      "Move the pointer in a square",
      "Click",
      "Play / pause",
      "Next host (switch)",
    }, on_activate = function(_, i)
      if i == 1 then
        if hid then hid:stop() hid = nil hold(false) status("HID device stopped")
        else
          local ok, err = ensure_on()
          if ok then hid, err = ble.hid{ name = "Tab5 Explorer HID" } end
          if not hid then status("HID: " .. tostring(err)) else hold(true) status("Advertising as \"Tab5 Explorer HID\"") end
        end
        rebuild(pages.hid)
        return
      end
      if not hid then status("Start the HID device first") return end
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
        status(#hosts == 0 and "No bonded hosts yet" or string.format("Host %d of %d", nxt + 1, #hosts))
      end
      if not ok then status("Failed: " .. tostring(err)) elseif i < 6 then status("Sent") end
      refresh()
    end }
  list:focus()
  col.primary = list
  if hid then set_tick(1000, refresh) end
end

-- ---- Capture -------------------------------------------------------------------------------------

-- On the SD card (Wireshark reads it from there); app data if the card is missing.
local function capture_dir()
  for _, d in ipairs({ "sd:/captures", "data:/captures" }) do
    local ok = pcall(fs.mkdir, d)
    if ok and fs.exists(d) then return d end
  end
  return "data:"
end

-- Only ask the capture for its status once this app started one: the first
-- ble.hci call of a run asks the user (developer permission).
local cap_on = false
local function cap_status()
  if not capture_path then return nil end
  local ok, c = pcall(ble.capture.status)
  if ok and c then cap_on = c.on end
  return ok and c or nil
end

local function toggle_capture()
  if not settings.devmode() then status("Capture needs developer mode (Settings > Developer)") return end
  local c = cap_status()
  if c and c.on then
    pcall(ble.capture.stop)
    local c2 = cap_status()
    status(c2 and string.format("Saved %d frames (Ctrl+O shows it)", c2.frames) or "Capture stopped")
  else
    local path = capture_dir() .. "/ble-" .. os.date("%Y%m%d-%H%M%S") .. ".btsnoop"
    local okc, r, err = pcall(ble.capture.start, path)
    if okc and r then
      capture_path, cap_on = path, true
      status("Capturing every HCI frame…")
    else
      status("Capture: " .. tostring(okc and err or r):gsub("^.-:%d+: ", ""))
    end
  end
  if page == 5 then rebuild(pages.capture) end
end

local function show_capture()
  if not capture_path then status("No capture yet — Ctrl+B starts one") return end
  -- Files reveals and selects the file; a Files that only opens folders gets the folder.
  local ok, err = apps.open(capture_path, "com.tab5os.files")
  if not ok and err ~= "cancelled" then ok, err = apps.open(capture_path:match("^(.*)/[^/]*$"), "com.tab5os.files") end
  if not ok and err ~= "cancelled" then status("Files: " .. tostring(err)) end
end

function pages.capture(col)
  col:label{ "Capture (btsnoop)", style = "title" }
  local devm = settings.devmode()
  col:label{ devm and "Every HCI frame between the Tab5 and its Bluetooth controller, to a file Wireshark opens."
             or "Needs developer mode: Settings > Developer.", style = "dim", wrap = true }
  if not devm then return end
  local info = col:label{ "", wrap = true }
  local last
  local function refresh()
    local c = cap_status()
    local name = capture_path and capture_path:match("[^/]+$")
    local t
    if c and c.on then t = string.format("Capturing to %s\n%d frames · %s", name or c.path:match("[^/]+$"), c.frames, size(c.written or 0))
    elseif name then t = string.format("Last capture: %s\n%d frames · %s", name, c and c.frames or 0, size(c and c.written or 0))
    else t = "Not capturing. Ctrl+B starts a capture; the system asks first." end
    if t ~= last then last = t info:set_text(t) end
  end
  refresh()
  local c = cap_status()
  local row = col:row{}
  local b = row:button{ c and c.on and "Stop capture" or "Start capture", hint = "Ctrl+B", on_press = toggle_capture }
  if capture_path then row:button{ "Show in Files", hint = "Ctrl+O", on_press = show_capture } end
  b:focus()
  col.primary = b
  if c and c.on then set_tick(1000, refresh) end
end

-- ---- window ---------------------------------------------------------------------------------------

local builders = { pages.scanner, pages.device, pages.advertise, pages.hid, pages.capture }

-- The list of pages with what each is doing (the pane in a narrow window).
local function page_hints()
  local n_adv = (adv.ext and 1 or 0) + (adv.other and 1 or 0) + (demo.srv and 1 or 0)
  return {
    scan.on and "scanning…" or (#scan.order > 0 and (#scan.order .. " found") or ""),
    conn and (peer and (peer.name or peer.addr) or "connected") or "",
    n_adv > 0 and (n_adv .. " on") or "",
    hid and "on" or "",
    cap_on and "capturing" or "",
  }
end

function show_home()
  at_home = true
  set_tick(nil)
  status("")
  if detail then detail:delete() end
  detail = split.right:column{ grow = 1 }
  detail:label{ "BLE Explorer", style = "title" }
  local h = page_hints()
  local items = {}
  for i, name in ipairs(PAGES) do items[i] = name .. "\t" .. h[i] end
  local list = detail:list{ grow = 1, items = items, on_activate = function(_, i) show(i, true) end }
  list:select(page)
  list:focus()
end

-- Show page i. focus: move the keyboard into it (else it stays in the sidebar).
function show(i, focus)
  page = i
  at_home = false
  if i ~= 1 or not (scan.on or scan.done) then status("") end
  if i ~= 1 then scan_list, scan_btn = nil, nil end
  if i ~= 2 then dev = {} end
  rebuild(builders[i])
  if not compact and not focus then win:find("pages"):focus() end
end

local function goto_page(i)
  if not compact then win:find("pages"):select(i) end
  if page ~= i or at_home then show(i, true) end
end

local function on_resize(_, w)
  if w > 0 then win_w = w end
  local c = w > 0 and w < COMPACT_PX
  if c == compact then return end
  compact = c
  split.left:hide(c)
  if not c then win:find("pages"):select(page) end
  show(page, c)
end

win = ui.window{ title = "BLE Explorer", on_resize = on_resize,
  ui.split{ id = "split", ratio = 0.2,
    ui.list{ id = "pages", items = PAGES,
             on_select = function(_, i) if i ~= page or at_home then show(i) end end,
             on_activate = function(_, i)
               if i ~= page then show(i) end
               if detail and detail.primary then detail.primary:focus() end
             end },
  },
}
split = win:find("split")

local function cmd(id, title, keys, fn) win:command{ id = id, title = title, keys = keys, fn = fn } end
for i, name in ipairs(PAGES) do cmd("page" .. i, "Go to " .. name, "Ctrl+" .. i, function() goto_page(i) end) end
cmd("scan", "Scan / stop scanning", "Ctrl+R", function() goto_page(1) start_scan("1m") end)
cmd("scan_long", "Scan 1M + coded PHY (long range)", "Ctrl+L", function() goto_page(1) start_scan("both") end)
cmd("read", "Read the characteristic", "R", function() read_chr() end)
cmd("write", "Write the field's value", "W", function() write_chr() end)
cmd("subscribe", "Subscribe / unsubscribe", "N", function() toggle_sub() end)
cmd("disconnect", "Disconnect", "Ctrl+D", function() disconnect() end)
cmd("capture", "Start / stop btsnoop capture", "Ctrl+B", function() goto_page(5) toggle_capture() end)
cmd("files", "Show capture in Files", "Ctrl+O", show_capture)
win:command{ id = "back", title = "Back", keys = "Esc", hidden = true, fn = function()
  if compact and not at_home then show_home()
  elseif not compact then win:find("pages"):focus() end
end }

-- Nothing runs while frozen: the live scan and page timers stop, and resume on screen.
function on_suspend()
  if scan.on then stop_scan() end
  if tick then timer.cancel(tick) tick = nil end
end
function on_resume()
  if tick_fn and not tick then tick = timer.every(tick_fn[1], tick_fn[2]) end
  if page == 1 and not at_home then flush() end
end

-- ---- self-check (≤ 1 min; needs no peer) -------------------------------------------------------

local function selfcheck()
  local sc = require("tb.selfcheck").new()
  stop_scan(true)                     -- one scan at a time: the self-check scans itself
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
