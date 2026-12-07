-- gboard_clip.lua (updated for index-izxGW1n_.js)
-- Hammerspoon <-> Gboard web clipboard (jasonwu1994/Gboard-patches)
-- Endpoints: POST /clipboard | GET /state | GET /status | GET /events (SSE)
-- Every request carries ?code=<pairing>&clientId=<uuid>
-- HTTPS port is always HTTP port + 1, so only the HTTP port is configurable.
--
-- Discovery policy: ONE scan only (Bonjour first, subnet sweep as fallback),
-- stopping as soon as a device is found. If nothing is found, a clickable popup
-- offers a rescan; ignore it and the script stays idle until you press
-- Connect / Find devices yourself.

local M = {}
local SETTINGS_KEY = "gboardclip.cfg"

----------------------------------------------------------------
-- CONFIG (persisted via hs.settings, editable from the menubar)
----------------------------------------------------------------
local defaults = {
  host = "",            -- last device found (filled in by discovery)
  port = 4455,          -- HTTP port; HTTPS = port + 1
  code = "",
  autoReceive = true, autoSend = false, autoConnect = true, autoRescan = true,
  paused = false,       -- pause = no automatic sending or receiving
  popupEnabled = true,
  transferNotifications = true,
  popupDuration = 3.5,
  popupMaxChars = 280,
  maxClipboardBytes = 2 * 1024 * 1024,
  imageSync = true,
  autoSendImages = true, -- independent of automatic text sending
  maxImageBytes = 16 * 1024 * 1024,
  logLevel = "info",
}
local cfg = {}
do
  local saved = hs.settings.get(SETTINGS_KEY) or {}
  for k, v in pairs(defaults) do
    if saved[k] ~= nil then cfg[k] = saved[k] else cfg[k] = v end
  end
end
local function saveCfg() hs.settings.set(SETTINGS_KEY, cfg) end

M.sendHotkey  = { {"cmd", "alt", "ctrl"}, "P" }
M.pauseHotkey = { {"ctrl", "cmd", "shift"}, "P" }
local CURL = "/usr/bin/curl"

----------------------------------------------------------------
-- STATE
----------------------------------------------------------------
local clientId    = hs.settings.get("gboardclip.clientId") or hs.host.uuid()
hs.settings.set("gboardclip.clientId", clientId)
local sseTask, retryTimer, pbWatcher, menubar
local buf         = ""
local wantOn      = false      -- user wants the connection up
local connected   = false      -- got a `meta` event from the portal
local clients     = {}         -- from `clients` events
local pending, lastEventKey = {}, nil
local receiveSerial = 0
local portalInstanceId
local applyClipboard, getClipboard, clearClipboard
local lastCount   = hs.pasteboard.changeCount()
local found       = {}         -- devices discovered by the LAN scan
local scanning    = false
local failCount   = 0          -- consecutive failed connects
local autoScanUsed = false     -- one automatic scan per outage; reset when connected
local connectionGeneration = 0
local scanGeneration = 0
local activeScanCancel
local connectionStartedAt, lastSyncAt, lastSyncDirection, lastError
local lastDiscoveryMethod = "not yet scanned"
local retryDelay = 3
local syncWatcher              -- forward declaration (defined near the bottom)
local LOG_LEVELS = { error = 1, warn = 2, info = 3, debug = 4 }

local function log(level, message)
  if (LOG_LEVELS[level] or 3) <= (LOG_LEVELS[cfg.logLevel] or 3) then
    print(string.format("[gboard-clip][%s] %s", level:upper(), tostring(message)))
  end
end

local note

local function setError(message)
  lastError = tostring(message)
  log("error", lastError)
  note(lastError)
end

local function validPort(n)
  return type(n) == "number" and n == math.floor(n) and n >= 1024 and n <= 65534
end

local function validIPv4(ip)
  if type(ip) ~= "string" then return false end
  local a,b,c,d = ip:match("^(%d+)%.(%d+)%.(%d+)%.(%d+)$")
  if not a then return false end
  for _, v in ipairs({a,b,c,d}) do if tonumber(v) > 255 then return false end end
  return true
end

local function byteCount(text) return #(text or "") end

local function httpPort()  return tonumber(cfg.port) or 4455 end
local function httpsPort() return httpPort() + 1 end

local function base()
  return string.format("http://%s:%d", cfg.host, httpPort())
end

local function url(path)
  local sep = path:find("?", 1, true) and "&" or "?"
  return base() .. path .. sep .. "code=" .. hs.http.encodeForQuery(cfg.code or "") .. "&clientId=" .. hs.http.encodeForQuery(clientId)
end

note = function(msg)
  hs.notify.new({ title = "Gboard Clipboard", informativeText = msg, withdrawAfter = 3 }):send()
end

local function configured() return cfg.host ~= nil and cfg.host ~= "" end

----------------------------------------------------------------
-- POPUP under the menubar icon (shows the actual clipboard text)
-- opts: { duration = seconds, onClick = function }
----------------------------------------------------------------
local popup, popupTimer

local function dismissPopup()
  if popupTimer then popupTimer:stop(); popupTimer = nil end
  if popup then
    local c = popup; popup = nil
    c:hide(0.2)
    hs.timer.doAfter(0.3, function() c:delete() end)
  end
end

local ACCENT = {
  sending={red=.38,green=.65,blue=.98}, failed={red=1,green=.41,blue=.38},
  send = { red = 0.35, green = 0.62, blue = 1.00 },   -- Mac -> phone (blue)
  recv = { red = 0.30, green = 0.85, blue = 0.50 },   -- phone -> Mac (green)
  info = { red = 0.72, green = 0.72, blue = 0.78 },   -- connected / resumed (grey)
  pause = { red = 1.00, green = 0.75, blue = 0.25 },  -- paused (amber)
  ask = { red = 1.00, green = 0.55, blue = 0.25 },    -- action needed (orange)
}

local function showPopup(text, dir, opts)
  opts = opts or {}
  if (dir == "send" or dir == "recv" or dir == "sending" or dir == "failed") and not cfg.transferNotifications then return end
  if not cfg.popupEnabled then opts.image = nil end
  if not text or text == "" then return end

  -- Disabling previews hides clipboard contents, not synchronization feedback.
  -- "ask" prompts are always shown because they need your action.
  if not cfg.popupEnabled then
    if dir == "send" then
      text = "Sent to phone"
    elseif dir == "recv" then
      text = "Received from phone"
    elseif dir == "sending" then text = "Sending clipboard…"
    elseif dir == "failed" then text = "Transfer failed"
    elseif dir ~= "ask" then
      return
    end
  end

  local accent = ACCENT[dir] or ACCENT.recv
  if popupTimer then popupTimer:stop(); popupTimer = nil end
  if popup then popup:delete(); popup = nil end

  local shown = (text:gsub("\r", "")):gsub("^%s+", "")
  shown = shown:gsub("%s+$", "")
  local MAX = math.max(40, math.min(2000, tonumber(cfg.popupMaxChars) or 280))
  local n = utf8.len(shown)
  if n and n > MAX then shown = shown:sub(1, utf8.offset(shown, MAX + 1) - 1) .. "…" end

  local lines = 0
  for ln in (shown .. "\n"):gmatch("(.-)\n") do
    lines = lines + math.max(1, math.ceil((utf8.len(ln) or #ln) / 42))
  end
  lines = math.min(lines, 8)
  local transfer = dir == "send" or dir == "recv" or dir == "sending" or dir == "failed"
  local heading = ({send="Delivered to phone",recv="Copied from phone",sending="Sending…",failed="Transfer failed"})[dir]
  local W, H = 340, lines * 17 + 22 + (transfer and 22 or 0) + (opts.image and 90 or 0)

  local sf = hs.screen.mainScreen():fullFrame()
  local ok, fr = pcall(function() return menubar and menubar:frame() end)
  local x, y
  if ok and fr and fr.w and fr.w > 0 then
    x = fr.x + fr.w / 2 - W / 2
    y = fr.y + fr.h + 6
  else
    x = sf.x + sf.w - W - 12
    y = sf.y + 30
  end
  x = math.max(sf.x + 8, math.min(x, sf.x + sf.w - W - 8))

  local radii = { xRadius = 12, yRadius = 12 }
  local c = hs.canvas.new({ x = x, y = y, w = W, h = H })
  c:level(hs.canvas.windowLevels.overlay)
  c:behavior(hs.canvas.windowBehaviors.canJoinAllSpaces + hs.canvas.windowBehaviors.stationary)
  c[1] = { type = "rectangle", action = "fill", roundedRectRadii = radii,
           fillColor = { white = 0.1, alpha = 0.95 }, trackMouseDown = true }
  c[2] = { type = "rectangle", action = "stroke", roundedRectRadii = radii,
           strokeColor = { red = accent.red, green = accent.green, blue = accent.blue, alpha = 0.35 },
           strokeWidth = 1, frame = { x = 0.5, y = 0.5, w = W - 1, h = H - 1 } }
  c[3] = { type = "rectangle", action = "fill", roundedRectRadii = { xRadius = 1.5, yRadius = 1.5 },
           fillColor = { red = accent.red, green = accent.green, blue = accent.blue, alpha = 1 },
           frame = { x = 9, y = 10, w = 3, h = H - 20 } }
  c[4] = { type = "text", text = shown, textColor = { white = 1, alpha = 0.95 },
           textFont = ".AppleSystemUIFont", textSize = 13, textLineBreak = "wordWrap",
           frame = { x = 20, y = transfer and 32 or 10, w = W - 32, h = lines * 17 + 2 } }
  if heading then c[5]={type="text",text=heading,textColor=accent,textSize=12,frame={x=20,y=9,w=W-32,h=20}} end
  if opts.image then c[6]={type="image",image=opts.image,imageScaling="scaleProportionally",frame={x=20,y=H-92,w=110,h=80}} end
  c:mouseCallback(function(_, msg)
    if msg == "mouseDown" then
      local onClick = opts.onClick
      dismissPopup()
      if onClick then onClick() end
    end
  end)
  c:show(0.15)
  popup = c
  popupTimer = hs.timer.doAfter(
    math.max(1, math.min(15, opts.duration or tonumber(cfg.popupDuration) or 3.5)), dismissPopup)
end

----------------------------------------------------------------
-- MENUBAR
----------------------------------------------------------------
local settingsWindow, settingsController, openSettings, updateSettings
local iconCache = {}
local function statusIcon(state)
  if iconCache[state] then return iconCache[state] end
  local c = hs.canvas.new({x=0,y=0,w=22,h=22})
  c[1]={type="rectangle",action="stroke",strokeColor={white=1,alpha=1},strokeWidth=1.7,roundedRectRadii={xRadius=2,yRadius=2},frame={x=4,y=4,w=13,h=16}}
  c[2]={type="rectangle",action="fill",fillColor={white=1,alpha=1},roundedRectRadii={xRadius=1,yRadius=1},frame={x=8,y=2,w=6,h=5}}
  local colors={connected={hex="#34C759"},paused={hex="#FF9500"},connecting={hex="#8E8E93"},disconnected={hex="#8E8E93"},transfer={hex="#007AFF"}}
  c[3]={type="circle",action=state=="connecting" and "stroke" or "fill",fillColor=colors[state],strokeColor=colors[state],strokeWidth=1.5,center={x=17,y=17},radius=3.5}
  local img=c:imageFromCanvas(); c:delete(); iconCache[state]=img; return img
end
local function refreshTitle()
  -- Every connection/pause state change passes through here, so this is also
  -- where the clipboard watcher is started or stopped (only runs when needed).
  if syncWatcher then syncWatcher() end
  if not menubar then return end
  -- Minimal single-glyph menu-bar presence; detailed state lives in the menu.
  local state = connected and (cfg.paused and "paused" or (next(pending) and "transfer" or "connected")) or ((scanning or wantOn) and "connecting" or "disconnected")
  local ok, img = pcall(statusIcon, state)
  if ok and img then menubar:setTitle(""); menubar:setIcon(img, false) else menubar:setTitle("▣") end
  local signature=tostring(connected)..tostring(scanning)..tostring(wantOn)..cfg.host
  if M.settingsSignature~=signature then M.settingsSignature=signature; if updateSettings then updateSettings() end end
  if menubar.setTooltip then
    local state = connected and (cfg.paused and "Paused" or "Connected")
      or (scanning and "Discovering devices") or (wantOn and "Reconnecting") or "Disconnected"
    menubar:setTooltip("Gboard Clipboard · " .. state .. (configured() and (" · " .. cfg.host) or ""))
  end
end

local function prompt(title, info, default, cb)
  hs.focus()
  local btn, text = hs.dialog.textPrompt(title, info, default or "", "Save", "Cancel")
  if btn == "Save" then cb(text) end
end

local connect, disconnect, useDevice, begin

local function togglePause()
  cfg.paused = not cfg.paused
  saveCfg()
  refreshTitle()
  showPopup(cfg.paused and "Sync paused" or "Sync active", cfg.paused and "pause" or "info")
end

-- Clickable prompt: click = scan once more. Ignore it and everything stays idle.
local function askRescan(reason)
  showPopup((reason or "Phone not found") .. "\nClick here to scan again", "ask",
    { duration = 10, onClick = function() connect() end })
end

-- Stop everything (no retries, no scanning) and ask what to do.
local function giveUp(reason)
  disconnect()
  askRescan(reason)
end

----------------------------------------------------------------
-- DEVICE DISCOVERY (one pass: Bonjour first, subnet sweep as fallback)
----------------------------------------------------------------
local function ipToNumber(ip)
  local a,b,c,d = ip:match("^(%d+)%.(%d+)%.(%d+)%.(%d+)$")
  if not a then return nil end
  return (((tonumber(a) * 256 + tonumber(b)) * 256 + tonumber(c)) * 256 + tonumber(d))
end

local function numberToIP(n)
  local d = n % 256; n = math.floor(n / 256)
  local c = n % 256; n = math.floor(n / 256)
  local b = n % 256; n = math.floor(n / 256)
  local a = n % 256
  return string.format("%d.%d.%d.%d", a, b, c, d)
end

local function localRange()
  local iface = hs.network.primaryInterfaces()
  if not iface then return nil end
  local details = hs.network.interfaceDetails(iface)
  local ip = details and details.IPv4 and details.IPv4.Addresses and details.IPv4.Addresses[1]
  local mask = details and details.IPv4 and details.IPv4.SubnetMasks and details.IPv4.SubnetMasks[1]
  local ipNum, maskNum = ipToNumber(ip or ""), ipToNumber(mask or "")
  if not ipNum or not maskNum then return nil end
  local network = (ipNum & maskNum)
  local broadcast = network | (0xFFFFFFFF ~ maskNum)
  local first, last = network + 1, broadcast - 1
  -- Avoid an unexpectedly huge sweep; Bonjour remains available on large LANs.
  if last - first > 1022 then return nil, nil, nil, ip end
  return first, last, ip
end

-- Service types browsed over Bonjour/mDNS. The phone only shows up here if the
-- patch advertises itself; otherwise the subnet sweep below finds it anyway.
M.bonjourTypes = { "_http._tcp.", "_https._tcp." }

local bonjourKeep = {}   -- keep service objects alive while resolving
local probeTasks = {}

-- Ask one host for /status; cb({ip=, clients=}) if it is the portal, else cb(nil)
local function probe(ip, cb, quick)
  local out = ""
  local connectTimeout = quick and "0.5" or "1"
  local maxTime = quick and "0.9" or "2"
  local t = hs.task.new(CURL,
    function(_, finalOut)
      if out == "" then out = finalOut or "" end
      local ok, obj = pcall(hs.json.decode, out)
      probeTasks[ip] = nil
      if ok and type(obj) == "table" and type(obj.pairingRequired) == "boolean" then
        cb({ ip = ip, clients = #(obj.clients or {}), name = obj.deviceName or obj.name })
      else
        cb(nil)
      end
    end,
    function(_, o) if o then out = out .. o end; return true end,
    { "-s", "--connect-timeout", connectTimeout, "-m", maxTime,
      string.format("http://%s:%d/status", ip, httpPort()) })
  probeTasks[ip] = t
  t:start()
end

-- Fast path: browse Bonjour, keep services on our port, verify with /status.
-- cb(list) fires whenever a verified device shows up. Returns a stop() function.
local function bonjourFind(cb)
  if not hs.bonjour then return function() end end
  local ports = { [httpPort()] = true, [httpsPort()] = true }
  local _, _, myip = localRange()
  local seen, list, browsers, alive = {}, {}, {}, true

  local function candidate(ip)
    if not alive or seen[ip] or ip == myip then return end
    seen[ip] = true
    probe(ip, function(entry)
      if entry and alive then list[#list + 1] = entry; cb(list) end
    end)
  end

  local function onService(svc)
    bonjourKeep[#bonjourKeep + 1] = svc
    svc:resolve(2, function(sv)
      if not alive then return end
      local okp, port = pcall(function() return sv:port() end)
      local okn, name = pcall(function() return sv:name() end)
      log("debug", string.format("bonjour: %s on port %s", okn and name or "?", okp and port or "?"))
      if not (okp and ports[port]) then return end
      local oka, addrs = pcall(function() return sv:addresses() end)
      if oka and type(addrs) == "table" then
        for _, addr in ipairs(addrs) do
          if addr:match("^%d+%.%d+%.%d+%.%d+$") then candidate(addr) end
        end
      end
    end)
  end

  for _, t in ipairs(M.bonjourTypes) do
    local ok, br = pcall(function()
      local b = hs.bonjour.new()
      b:findServices(t, "local", 2.2, function(...)
        for _, arg in ipairs({ ... }) do            -- pick out the service object
          if type(arg) == "userdata" then
            local okr, r = pcall(function() return arg.resolve end)
            if okr and r then onService(arg); break end
          end
        end
      end)
      return b
    end)
    if ok and br then browsers[#browsers + 1] = br end
  end

  return function()
    alive = false
    for _, b in ipairs(browsers) do pcall(function() b:stop() end) end
    bonjourKeep = {}
  end
end

-- Slow path: probe every host in the local subnet. cb(list) when the sweep ends.
-- onHit(entry) fires on every verified device so the caller can stop early;
-- the sweep itself stops pumping as soon as isCurrent() turns false.
local function sweep(cb, isCurrent, onHit)
  local first, last, myip = localRange()
  if not first then
    log("warn", "Subnet unavailable or too large; use manual IP")
    cb({})
    return
  end
  local nextIP, active, results, done = first, 0, {}, false
  local LIMIT = 32
  local function pump()
    if done or (isCurrent and not isCurrent()) then return end
    while active < LIMIT and nextIP <= last do
      local ip = numberToIP(nextIP); nextIP = nextIP + 1
      if ip ~= myip then
        active = active + 1
        probe(ip, function(entry)
          active = active - 1
          if entry then
            results[#results + 1] = entry
            if onHit then onHit(entry) end
          end
          if nextIP > last and active == 0 then
            done = true
            cb(results)
          else pump() end
        end)
      end
    end
    if nextIP > last and active == 0 and not done then done = true; cb(results) end
  end
  pump()
end

-- Find the phone. Bonjour runs first; the subnet sweep only starts if Bonjour
-- has produced nothing after 1.5s. The moment a verified device appears
-- (plus a 0.6s grace window to catch a second one) everything is stopped.
-- cb(list) gets {{ip=..., clients=n}, ...}; an empty list means "not found".
function M.scan(cb)
  if scanning then return end
  scanning = true
  scanGeneration = scanGeneration + 1
  local myGeneration = scanGeneration
  refreshTitle()
  local finished, stopBonjour = false, function() end
  local graceTimer, sweepTimer
  local results, seen = {}, {}
  local function addAll(list)
    for _, d in ipairs(list or {}) do
      if d.ip and not seen[d.ip] then seen[d.ip] = true; results[#results + 1] = d end
    end
  end
  local function current() return scanning and scanGeneration == myGeneration end
  local function stopTimers()
    if graceTimer then graceTimer:stop(); graceTimer = nil end
    if sweepTimer then sweepTimer:stop(); sweepTimer = nil end
  end
  local function finish(list, method)
    if finished or not current() then return end
    finished = true
    stopTimers()
    stopBonjour()
    scanning = false
    addAll(list)
    table.sort(results, function(a,b) return a.ip < b.ip end)
    found = results
    lastDiscoveryMethod = method or "Bonjour + subnet scan"
    log("info", "Discovery finished: " .. #results .. " device(s) via " .. lastDiscoveryMethod)
    refreshTitle()
    if cb then cb(results) end
  end
  local function foundOne(method)
    if graceTimer or finished then return end
    graceTimer = hs.timer.doAfter(0.6, function() graceTimer = nil; finish({}, method) end)
  end

  stopBonjour = bonjourFind(function(list) addAll(list); foundOne("Bonjour") end)
  sweepTimer = hs.timer.doAfter(1.5, function()
    sweepTimer = nil
    if not current() or finished then return end
    sweep(function(list)
      addAll(list)
      finish({}, "Subnet scan")
    end, current, function(entry) addAll({ entry }); foundOne("Subnet scan") end)
  end)
  activeScanCancel = function()
    if finished then return end
    finished = true
    stopTimers()
    stopBonjour()
    scanning = false
    scanGeneration = scanGeneration + 1
    refreshTitle()
  end
end

-- One device -> use it. Several -> prefer the remembered one, else let the
-- user choose from the Devices menu. None -> nil.
local function pickDevice(list, preferred)
  if #list == 1 then return list[1].ip end
  for _, d in ipairs(list) do
    if d.ip == preferred then return d.ip end
  end
  return nil
end

----------------------------------------------------------------
-- MENU
----------------------------------------------------------------
local function findDevices()
  if scanning then return end
  M.scan(function(list)
    if #list == 0 then note("No nearby phones found")
    elseif #list == 1 then useDevice(list[1].ip)
    elseif openSettings then openSettings("Devices") end
  end)
end
local function diagnostics()
  hs.pasteboard.setContents(table.concat({"Gboard Clipboard", "Host: "..cfg.host, "Port: "..httpPort(), "Discovery: "..lastDiscoveryMethod, "Last error: "..tostring(lastError or "none")}, "\n"))
  lastCount=hs.pasteboard.changeCount()
end
local function buildMenu()
  local items = {{title=connected and (cfg.paused and "Gboard Clipboard · Paused" or "Gboard Clipboard · Connected") or (scanning and "Finding phone…" or (wantOn and "Connecting…" or "Gboard Clipboard · Disconnected")),disabled=true},{title="-"}}
  local function add(title,fn,extra) local i=extra or {}; i.title=title;i.fn=fn;items[#items+1]=i end
  if connected then
    add("Send clipboard",function() M.sendCurrent() end,{disabled=cfg.paused})
    add("Get phone clipboard",getClipboard)
    items[#items+1]={title="-"}
    add(cfg.paused and "Resume syncing" or "Pause syncing",togglePause)
    add("Automatic sync…",function() openSettings("Sync") end,{checked=not cfg.paused and (cfg.autoReceive or cfg.autoSend or (cfg.imageSync and cfg.autoSendImages))})
    add("Switch device…",function() openSettings("Devices") end)
  elseif wantOn or scanning then add("Cancel connection",disconnect)
  else add("Connect",connect);add("Find nearby devices",findDevices) end
  items[#items+1]={title="-"}
  add("Settings…",function() openSettings("General") end)
  if connected then add("Disconnect",disconnect) end
  return items
end
local function esc(v) return tostring(v or ""):gsub("&","&amp;"):gsub("<","&lt;"):gsub(">","&gt;"):gsub('"',"&quot;"):gsub("'","&#39;") end
local settingsTab="General"
local function settingsHTML()
  local parts={[[<!doctype html><html><head><meta charset="utf-8"><style>
  :root{color-scheme:light dark;font:14px -apple-system,BlinkMacSystemFont,sans-serif}body{margin:0;padding:22px;background:Canvas;color:CanvasText}nav{display:flex;gap:8px;margin-bottom:22px}button{font:inherit;border:1px solid #8885;border-radius:8px;padding:8px 12px;background:transparent;color:inherit;cursor:pointer}button.active{background:#007aff;color:white;border-color:#007aff}h2{font-size:19px;margin:0 0 5px}p{color:GrayText;font-size:12px;margin:0 0 18px}.line{display:flex;align-items:center;justify-content:space-between;gap:12px;padding:12px 0;border-bottom:1px solid #8883}input[type=checkbox]{accent-color:#007aff;width:18px;height:18px}input,select{font:inherit;max-width:150px}small{color:GrayText}.actions{display:flex;flex-wrap:wrap;gap:8px;margin-top:16px}</style></head><body><nav>]]}
  local function put(v) parts[#parts+1]=v end
  local function button(label,action,active) put('<button class="'..(active and 'active' or '')..'" onclick="send(\''..action..'\')">'..esc(label)..'</button>') end
  for _,tab in ipairs({"General","Sync","Devices","Advanced"}) do button(tab,"tab:"..tab,settingsTab==tab) end
  put('</nav><h2>'..settingsTab..'</h2>')
  local function toggle(k,label) put('<label class="line">'..esc(label)..'<input type="checkbox" '..(cfg[k] and 'checked' or '')..' onchange="send(\'toggle:'..k..'\')"></label>') end
  local function field(k,label,kind) put('<label class="line">'..esc(label)..'<input type="'..kind..'" value="'..esc(cfg[k])..'" onchange="send(\'field:'..k..'\',this.value)"></label>') end
  if settingsTab=="General" then
    put('<p>Connection and notification preferences.</p>');toggle("autoConnect","Connect on startup");toggle("autoRescan","Find phone again after connection loss");toggle("popupEnabled","Show clipboard contents and thumbnails");toggle("transferNotifications","Show transfer notifications");field("popupDuration","Preview duration (seconds)","number")
  elseif settingsTab=="Sync" then
    put('<p>Choose what is shared automatically. Clipboard screenshots are images.</p>');toggle("autoReceive","Receive from phone");toggle("autoSend","Send copied text");toggle("imageSync","Enable image transfer");toggle("autoSendImages","Send copied images and screenshots");toggle("paused","Pause automatic sync")
  elseif settingsTab=="Devices" then
    put('<p>'..(connected and 'Connected to your phone' or (scanning and 'Finding nearby phones…' or 'Not connected'))..'</p>')
    for _,d in ipairs(found) do put('<div class="line">'..esc(d.name or 'Android phone')..' <small>'..esc(d.ip)..'</small>');button(d.ip==cfg.host and 'Selected' or 'Connect','device:'..d.ip);put('</div>') end
    field("host","Phone IP address","text");field("code","Pairing code","password");put('<div class="actions">');button("Find nearby devices","scan");button("Connect","connect");put('</div>')
  else
    put('<p>Network configuration and troubleshooting.</p>');field("port","HTTP port","number");field("popupMaxChars","Preview length","number");put('<div class="line">Maximum image size <small>16 MiB</small></div><label class="line">Log level<select onchange="send(\'field:logLevel\',this.value)">');for _,v in ipairs({"error","warn","info","debug"}) do put('<option '..(cfg.logLevel==v and 'selected' or '')..'>'..v..'</option>') end;put('</select></label><div class="actions">');button("Copy diagnostics","diagnostics");button("Open web portal","portal");button("Clear phone clipboard","clear");button("Stop utility","stop");put('</div>')
  end
  put([[<script>function send(action,value){window.webkit.messageHandlers.gclipSettings.postMessage({action:action,value:value===undefined?null:value})}document.addEventListener("keydown",function(e){if(e.key==="Escape"){e.preventDefault();e.stopPropagation();send("close")}},true);</script></body></html>]])
  return table.concat(parts)
end
updateSettings=function() if settingsWindow and settingsWindow:isVisible() then settingsWindow:html(settingsHTML()) end end
openSettings=function(tab)
  settingsTab=tab or settingsTab
  if not settingsWindow then
    settingsController=hs.webview.usercontent.new("gclipSettings")
    settingsController:setCallback(function(msg)
      local data=msg.body; if type(data)~="table" or type(data.action)~="string" then return end
      local action,key=data.action:match("^(%w+):(.+)$");local v=data.value
      if action=="tab" and ({General=true,Sync=true,Devices=true,Advanced=true})[key] then settingsTab=key
      elseif action=="toggle" and ({autoConnect=true,autoRescan=true,popupEnabled=true,transferNotifications=true,autoReceive=true,autoSend=true,imageSync=true,autoSendImages=true,paused=true})[key] then cfg[key]=not cfg[key];saveCfg();refreshTitle()
      elseif action=="field" then
        local n=tonumber(v);local valid=false;local reconnect=wantOn
        if key=="port" and validPort(n) then cfg.port=n;valid=true
        elseif key=="host" and validIPv4(v) then if reconnect then disconnect() end;cfg.host=v;valid=true
        elseif key=="code" and type(v)=="string" then cfg.code=v:gsub("%D","");valid=true
        elseif key=="popupDuration" and n and n>=1 and n<=15 then cfg[key]=n;valid=true
        elseif key=="popupMaxChars" and n and n>=40 and n<=2000 then cfg[key]=math.floor(n);valid=true
        elseif key=="logLevel" and LOG_LEVELS[v] then cfg[key]=v;valid=true end
        if valid then saveCfg();if reconnect and (key=="port" or key=="host" or key=="code") then disconnect();connect() end else note("Invalid setting") end
      elseif action=="device" then useDevice(key)
      elseif data.action=="scan" then findDevices()
      elseif data.action=="connect" then disconnect();connect()
      elseif data.action=="diagnostics" then diagnostics()
      elseif data.action=="portal" and configured() then hs.urlevent.openURL(base().."/?code="..hs.http.encodeForQuery(cfg.code))
      elseif data.action=="clear" and connected then clearClipboard()
      elseif data.action=="close" then if settingsWindow then settingsWindow:hide() end;return
      elseif data.action=="stop" then M.stop();return end
      updateSettings()
    end)
    local f=hs.screen.mainScreen():frame()
    settingsWindow=hs.webview.new({x=f.x+(f.w-570)/2,y=f.y+(f.h-510)/2,w=570,h=510},{developerExtrasEnabled=false},settingsController)
    settingsWindow:windowStyle({"titled","closable","miniaturizable","resizable"}):windowTitle("Gboard Clipboard Settings"):titleVisibility("visible"):transparent(false):allowTextEntry(true):closeOnEscape(true):deleteOnClose(false)
  end
  settingsWindow:html(settingsHTML()):show():bringToFront(true)
end

local function decode(body)
  local ok, obj = pcall(hs.json.decode, body or "")
  if ok and type(obj) == "table" then return obj end
end

local function finishAck(obj, fallback)
  if type(obj) ~= "table" then return end
  local id = obj.messageId or fallback
  local item = id and pending[id]
  if not item or (obj.clientId and obj.clientId ~= clientId) then return end
  if obj.status ~= "applied" and obj.status ~= "failed" and type(obj.ok) ~= "boolean" then return end
  pending[id] = nil
  refreshTitle()
  if item.timer then item.timer:stop() end
  if obj.ok == false or obj.status == "failed" then
    lastError="Phone failed to apply clipboard: " .. tostring(obj.error or "unknown error"); log("error",lastError); showPopup(lastError,"failed")
  else
    lastSyncAt, lastSyncDirection, lastError = os.time(), "Mac → phone", nil
    showPopup(item.preview, "send", {image=item.image})
  end
end

local function sendPayload(path, body, mime, id, preview, image)
  local generation = connectionGeneration
  local item = {preview = preview,image=image}
  pending[id] = item
  refreshTitle();showPopup(preview,"sending",{image=image})
  item.timer = hs.timer.doAfter(20, function()
    if pending[id] == item then pending[id] = nil; refreshTitle(); lastError="Phone acknowledgement timed out";showPopup(lastError,"failed") end
  end)
  hs.http.asyncPost(url(path), body, { ["Content-Type"] = mime }, function(status, response)
    if generation ~= connectionGeneration or not pending[id] then return end
    if status >= 200 and status < 300 then
      finishAck(decode(response), id)
    else
      finishAck({ok=false, error=(status == 401 or status == 403) and "Pairing code rejected" or ("HTTP " .. tostring(status))}, id)
    end
  end)
end

function M.send(text)
  if not connected or cfg.paused or type(text) ~= "string" or text == "" then return end
  if #text > cfg.maxClipboardBytes then setError("Clipboard exceeds text size limit"); return end
  local id = hs.host.uuid()
  sendPayload("/clipboard", hs.json.encode({text=text, clientId=clientId, messageId=id}), "application/json", id, text)
end

local function sendImageBytes(bytes, mime, filename)
  if type(bytes) ~= "string" or #bytes == 0 then setError("Empty image"); return end
  if #bytes > cfg.maxImageBytes then setError("Image exceeds 16 MiB limit"); return end
  local id = hs.host.uuid()
  local thumbnail
  if cfg.popupEnabled then local ok,img=pcall(hs.image.imageFromURL,"data:"..mime..";base64,"..hs.base64.encode(bytes));if ok then thumbnail=img end end
  sendPayload("/clipboard-image?messageId=" .. hs.http.encodeForQuery(id) .. "&fileName=" .. hs.http.encodeForQuery(filename), bytes, mime, id, filename .. " · " .. string.format("%.1f MB",#bytes/1048576), thumbnail)
end

function M.sendImage(image)
  if not connected or cfg.paused or not cfg.imageSync or not image then return end
  local ok, encoded = pcall(function() return image:encodeAsURLString(true, "PNG") end)
  local data = ok and type(encoded) == "string" and encoded:match("^data:image/[^;]+;base64,(.+)$")
  if not data then setError("Could not encode clipboard image"); return end
  sendImageBytes(hs.base64.decode(data), "image/png", "clipboard.png")
end

local function clipboardImage()
  -- Preserve original PNG/JPEG bytes when available (including Retina screenshots).
  for _, fmt in ipairs({{"public.png", "image/png", "clipboard.png"}, {"public.jpeg", "image/jpeg", "clipboard.jpg"}}) do
    local ok, bytes = pcall(hs.pasteboard.readDataForUTI, nil, fmt[1])
    if ok and type(bytes) == "string" and #bytes > 0 then return bytes, fmt[2], fmt[3] end
  end
  local ok, image = pcall(hs.pasteboard.readImage)
  if ok and image then return nil, nil, nil, image end
  -- Finder copies a file URL rather than bitmap data; only accept local image files.
  local okURL, u = pcall(hs.pasteboard.readURL)
  if okURL and type(u) == "string" and u:match("^file:///") then
    local path = u:sub(8):gsub("%%(%x%x)", function(h) return string.char(tonumber(h,16)) end)
    local ext = path:lower():match("%.([%w]+)$")
    local allowed = {png=true,jpg=true,jpeg=true,tiff=true,tif=true,gif=true,webp=true,heic=true,bmp=true}
    if allowed[ext] then
      local success, img = pcall(hs.image.imageFromPath, path)
      if success and img then return nil, nil, nil, img end
    end
  end
end

function M.sendCurrent(automatic)
  if not connected or cfg.paused then return end
  if cfg.imageSync then
    local bytes, mime, filename, image = clipboardImage()
    if bytes or image then
      if automatic ~= true or cfg.autoSendImages then
        if bytes then sendImageBytes(bytes, mime, filename) else M.sendImage(image) end
      end
      return
    end
  end
  if automatic ~= true or cfg.autoSend then M.send(hs.pasteboard.getContents()) end
end

applyClipboard = function(obj, manual)
  if type(obj) ~= "table" then return end
  if not manual and (not cfg.autoReceive or cfg.paused or obj.clientId == clientId or obj.source == "desktop") then return end
  local image = type(obj.imageId) == "string" and type(obj.imageUrl) == "string"
  local text = type(obj.text) == "string" and obj.text or ""
  if not image and text == "" then if manual then note("Phone clipboard is empty") end; return end
  local key = table.concat({tostring(obj.source or ""), tostring(obj.clientId or ""), tostring(obj.updatedAtMs or ""), image and obj.imageId or text}, "|")
  if not manual and key == lastEventKey then return end
  receiveSerial = receiveSerial + 1
  local serial, generation, count = receiveSerial, connectionGeneration, hs.pasteboard.changeCount()
  local function applied(preview, thumbnail)
    lastEventKey = key
    lastCount = hs.pasteboard.changeCount()
    lastSyncAt, lastSyncDirection, lastError = os.time(), "Phone → Mac", nil
    showPopup(preview, "recv", {image=thumbnail})
  end
  if image then
    if not cfg.imageSync then return end
    -- Only fetch relative media paths from the paired portal, never arbitrary hosts.
    local path = obj.imageUrl
    if not path:match("^/media/[%w%._%-]+$") then setError("Unsupported image URL"); return end
    if tonumber(obj.sizeBytes) and tonumber(obj.sizeBytes) > cfg.maxImageBytes then setError("Incoming image too large"); return end
    hs.http.asyncGet(url(path), nil, function(status, body)
      if generation ~= connectionGeneration or serial ~= receiveSerial or hs.pasteboard.changeCount() ~= count then return end
      if not manual and (cfg.paused or not cfg.autoReceive) then return end
      if status ~= 200 or type(body) ~= "string" or #body > cfg.maxImageBytes then setError("Image download failed or exceeded size limit"); return end
      local mime = body:sub(1,8) == "\137PNG\r\n\26\n" and "image/png" or body:sub(1,3) == "\255\216\255" and "image/jpeg" or body:sub(1,3) == "GIF" and "image/gif" or (body:sub(1,4) == "RIFF" and body:sub(9,12) == "WEBP") and "image/webp"
      if not mime then setError("Unsupported image format"); return end
      local ok, img = pcall(hs.image.imageFromURL, "data:" .. mime .. ";base64," .. hs.base64.encode(body))
      if not ok or not img or not hs.pasteboard.writeObjects(img) then setError("Could not copy image to Mac"); return end
      applied("Image · "..string.format("%.1f MB",#body/1048576), img)
    end)
  else
    if #text > cfg.maxClipboardBytes then setError("Incoming clipboard exceeds text size limit"); return end
    if hs.pasteboard.setContents(text) == false then setError("Could not update Mac clipboard"); return end
    applied(text)
  end
end

getClipboard = function()
  local generation = connectionGeneration
  hs.http.asyncGet(url("/state"), nil, function(status, body)
    if generation ~= connectionGeneration then return end
    local obj = decode(body)
    if status ~= 200 or not obj then setError("Could not read phone clipboard (HTTP " .. tostring(status) .. ")"); return end
    applyClipboard(obj, true)
  end)
end

clearClipboard = function()
  hs.focus()
  local button = hs.dialog.blockAlert("Clear phone clipboard?", "This clears the portal clipboard.", "Clear", "Cancel")
  if button ~= "Clear" then return end
  hs.http.asyncPost(url("/clear"), "", {}, function(status)
    if status >= 200 and status < 300 then note("Portal clipboard cleared") else setError("Clear failed: HTTP " .. tostring(status)) end
  end)
end

local function handleEvent(name, data)
  local obj = decode(data)
  if name == "meta" and obj and type(obj.portalInstanceId) == "string" and type(obj.clientId) == "string" and tonumber(obj.connectedAtMs) then
    if portalInstanceId ~= obj.portalInstanceId then lastEventKey = nil end
    portalInstanceId = obj.portalInstanceId
    local wasConnected = connected
    connected = true; failCount = 0; retryDelay = 3; lastError = nil; autoScanUsed = false
    refreshTitle()
    if not wasConnected then showPopup("Phone connected", "info") end
  elseif name == "clients" and obj then
    clients = type(obj.clients) == "table" and obj.clients or {}
  elseif name == "clipboard" and obj then
    applyClipboard(obj, false)
  elseif name == "kicked" then
    setError("This Mac was disconnected by the portal; check pairing")
    disconnect()
  elseif name == "ack" then
    finishAck(obj)
  end
end

-- SSE parser. Splits events on a blank line (\n\n or \r\n\r\n), normalizes line
-- endings per line instead of re-processing the whole buffer, only searches
-- the newly arrived bytes for a delimiter, and trims the buffer once per chunk.
local function feed(chunk)
  local searchFrom = math.max(1, #buf - 3)   -- a delimiter may straddle two chunks
  buf = buf .. chunk
  if #buf > 8 * 1024 * 1024 then buf = ""; setError("Oversized SSE buffer"); return end
  local start = 1                            -- beginning of the unprocessed region
  while true do
    local s, e = buf:find("\r?\n\r?\n", math.max(start, searchFrom))
    if not s then break end
    local block = buf:sub(start, s - 1)
    start = e + 1
    searchFrom = start
    local name, data = "message", {}
    for line in block:gmatch("[^\r\n]+") do
      local k, v = line:match("^(%w+):%s?(.*)$")
      if k == "event" then name = v elseif k == "data" then data[#data + 1] = v end
    end
    if #data > 0 or name == "kicked" then handleEvent(name, table.concat(data, "\n")) end
  end
  if start > 1 then buf = buf:sub(start) end
end

local function openStream()
  if sseTask or not wantOn or not configured() then return end
  local generation = connectionGeneration
  buf = ""
  local task
  task = hs.task.new(CURL,
    function()
      if generation ~= connectionGeneration then return end
      if sseTask == task then sseTask = nil end
      connected = false; clients = {}
      if not wantOn then refreshTitle(); return end
      failCount = failCount + 1
      refreshTitle()

      -- After 3 failed attempts: scan ONCE. Found -> reconnect (new IP if it moved).
      -- Not found, or already scanned this outage -> stop and ask; stay idle.
      if failCount >= 3 and not scanning then
        if not cfg.autoRescan then giveUp("Phone unreachable"); return end
        failCount = 0
        if autoScanUsed then giveUp("Phone unreachable"); return end
        autoScanUsed = true
        M.scan(function(list)
          if not wantOn then return end
          local pick = pickDevice(list, cfg.host)
          if not pick then
            if #list > 1 then
              disconnect(); openSettings("Devices")
            else
              giveUp("Phone not found")
            end
            return
          end
          if pick ~= cfg.host then
            cfg.host = pick; saveCfg()
            log("info", "Phone moved; reconnecting")
          end
          begin()
        end)
        return
      end

      -- Normal short outage: single-curl retry with backoff (no scanning).
      if retryTimer then retryTimer:stop() end
      retryDelay = math.min(30, math.max(3, retryDelay * 1.7))
      retryTimer = hs.timer.doAfter(retryDelay, openStream)
    end,
    function(_, out) if generation == connectionGeneration and out and #out > 0 then feed(out) end; return true end,
    { "-fsSN", "--no-buffer", "--connect-timeout", "5",
      "-H", "Accept: text/event-stream", url("/events") })
  sseTask = task
  task:start()
end

-- Start streaming from cfg.host
begin = function()
  wantOn = true
  connectionGeneration = connectionGeneration + 1
  local generation = connectionGeneration
  connected = false
  connectionStartedAt = os.time()
  retryDelay = 3
  refreshTitle()
  hs.http.asyncGet(url("/status"), nil, function(status, body)
    if generation ~= connectionGeneration then return end
    if status == 200 then
      local ok, statusObj = pcall(hs.json.decode, body or "")
      if ok and type(statusObj) == "table" and statusObj.pairingRequired and not statusObj.pairingVerified then
        setError("Pairing code not accepted — update it from the menu")
        disconnect()
      end
    elseif status == 401 or status == 403 then
      setError("Authentication failed — check the pairing code")
      disconnect()
    elseif status then
      log("warn", "Status check returned HTTP " .. tostring(status))
    end
  end)
  openStream()
end

-- Connect quickly to the last-known phone first. Only if it cannot be reached
-- is ONE scan run. If that finds nothing: popup, then idle (no retries, no
-- further scans) until you click the popup, press Connect, or use Find devices.
connect = function()
  if scanning then return end
  wantOn = true
  autoScanUsed = false
  refreshTitle()

  local function scanOnce(preferred)
    autoScanUsed = true
    M.scan(function(list)
      if not wantOn then return end
      local pick = pickDevice(list, preferred)
      if pick then
        cfg.host = pick
        saveCfg()
        begin()
      elseif #list > 1 then
        disconnect(); openSettings("Devices")
      else
        giveUp("Phone not found")
      end
    end)
  end

  if configured() then
    local rememberedHost = cfg.host
    probe(rememberedHost, function(entry)
      if not wantOn or cfg.host ~= rememberedHost then return end
      if entry then
        log("info", "Remembered device responded; skipping network discovery")
        begin()
      else
        log("info", "Remembered device did not respond; scanning once")
        scanOnce(rememberedHost)
      end
    end, true)
  else
    scanOnce(nil)
  end
end

disconnect = function()
  wantOn = false
  for _, item in pairs(pending) do if item.timer then item.timer:stop() end end
  pending = {}
  receiveSerial = receiveSerial + 1
  lastEventKey = nil
  connectionGeneration = connectionGeneration + 1
  if activeScanCancel then activeScanCancel(); activeScanCancel = nil end
  if retryTimer then retryTimer:stop(); retryTimer = nil end
  if sseTask then sseTask:terminate(); sseTask = nil end
  connected = false; clients = {}; connectionStartedAt = nil
  refreshTitle()
end

useDevice = function(ip)
  if not validIPv4(ip) then note("Enter a valid IPv4 address"); return end
  disconnect()
  autoScanUsed = false
  cfg.host = ip; saveCfg()
  begin()
end

----------------------------------------------------------------
-- AUTO-SEND WATCHER (only runs while auto-send + connected + not paused)
----------------------------------------------------------------
syncWatcher = function()
  local need = (cfg.autoSend or (cfg.imageSync and cfg.autoSendImages)) and connected and not cfg.paused
  if need and not pbWatcher then
    lastCount = hs.pasteboard.changeCount()   -- ignore anything copied while off
    pbWatcher = hs.timer.doEvery(0.5, function()
      local c = hs.pasteboard.changeCount()
      if c == lastCount then return end
      lastCount = c
      M.sendCurrent(true)
    end)
  elseif not need and pbWatcher then
    pbWatcher:stop(); pbWatcher = nil
  end
end

----------------------------------------------------------------
-- LIFECYCLE
----------------------------------------------------------------
function M.start()
  log("info", "Starting Gboard Clipboard")
  if menubar then M.stop() end
  menubar = hs.menubar.new()
  -- A right mouse event over the status item opens settings instead of the quick menu.
  M.mouseTap=hs.eventtap.new({hs.eventtap.event.types.rightMouseDown},function()
    if not menubar then return false end
    local f=menubar:frame();local p=hs.mouse.absolutePosition()
    if f and p.x>=f.x and p.x<=f.x+f.w and p.y>=f.y and p.y<=f.y+f.h then hs.timer.doAfter(0,function() openSettings("Advanced") end);return true end
    return false
  end):start()
  -- popupMenu uses the menu provided via setMenu; use a separate off-bar menu.
  M.quickMenu=hs.menubar.new(false); M.quickMenu:setMenu(buildMenu())
  menubar:setClickCallback(function(mods)
    if mods and mods.ctrl then openSettings("Advanced");return end
    M.quickMenu:setMenu(buildMenu());local f=menubar:frame();M.quickMenu:popupMenu(f and {x=f.x,y=f.y+f.h} or hs.mouse.absolutePosition())
  end)
  refreshTitle()
  if M.hk then M.hk:delete() end
  if M.sendHotkey then
    M.hk = hs.hotkey.bind(M.sendHotkey[1], M.sendHotkey[2], M.sendCurrent)
  end
  if M.pausehk then M.pausehk:delete() end
  if M.pauseHotkey then
    M.pausehk = hs.hotkey.bind(M.pauseHotkey[1], M.pauseHotkey[2], togglePause)
  end
  if cfg.autoConnect then connect() end
  return M
end

function M.stop()
  log("info", "Stopping Gboard Clipboard")
  disconnect()
  dismissPopup()
  if pbWatcher then pbWatcher:stop(); pbWatcher = nil end
  if M.hk then M.hk:delete() end
  if M.pausehk then M.pausehk:delete() end
  if M.mouseTap then M.mouseTap:stop(); M.mouseTap=nil end
  if M.quickMenu then M.quickMenu:delete(); M.quickMenu=nil end
  if settingsWindow then settingsWindow:delete(); settingsWindow=nil; settingsController=nil end
  if menubar then menubar:delete(); menubar = nil end
end

-- Spoonfeeder loads files with dofile(), which ignores return values,
-- so the script starts itself and keeps a global to avoid garbage collection.
if gclip and gclip.stop then gclip.stop() end
gclip = M.start()
return M