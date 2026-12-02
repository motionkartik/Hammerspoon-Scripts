-- Aural by @motionkartik

if _G.aural and _G.aural.stop then _G.aural.stop() end
local aural = { version = "2.0" }
local defaults = {
    scrollSensitivity = 0.30,
    lineSensitivity = 1.0,
    invertScroll = true,
    ignoreMomentum = true,
    hudEnabled = true,
    hudDuration = 1.2,
    debug = false,
}
local settingsKey = "aural.v2.preferences"
local saved = hs.settings.get(settingsKey)
aural.config = {}
local function validPreference(key, value)
    local default = defaults[key]
    if default == nil or type(value) ~= type(default) then return false end
    if type(value) == "number" then
        return value == value and value >= 0.01 and value <= 10
    end
    return true
end
for key, value in pairs(defaults) do
    aural.config[key] = type(saved) == "table" and validPreference(key, saved[key])
        and saved[key] or value
    if type(saved) == "table" and validPreference(key, saved[key]) then
        aural.config[key] = saved[key]
    end
end
function aural.setPreference(key, value)
    assert(validPreference(key, value), "Invalid Aural preference: " .. tostring(key))
    aural.config[key] = value
    hs.settings.set(settingsKey, aural.config)
    if key == "hudEnabled" and not value and aural.hideHUD then aural.hideHUD() end
    return value
end
function aural.resetPreferences()
    for key, value in pairs(defaults) do aural.config[key] = value end
    hs.settings.set(settingsKey, aural.config)
end

-- Set to true for verbose console logging while debugging.


local function log(...)
    if aural.config.debug then
        print("[Aural]", ...)
    end
end

-- ── Paths ──

local function scriptDir()
   local source = debug.getinfo(1, "S").source:sub(2)
   return source:match("(.*/)") or "./"
end

local SCRIPT_DIR = scriptDir()
local ICON_DIR = SCRIPT_DIR .. "aural-icons/"
local SFSYMBOL_BIN = SCRIPT_DIR .. "sfsymbol-export"
local SWIFT_SOURCE = SCRIPT_DIR .. "sfsymbol_export.swift"

hs.fs.mkdir(ICON_DIR)

local function fileExists(path)
    local f = io.open(path, "r")
    if f then
        f:close()
        return true
    end
    return false
end

local function needsRebuild()
    if not fileExists(SFSYMBOL_BIN) then
        return true
    end

    local src = hs.fs.attributes(SWIFT_SOURCE, "modification")
    local bin = hs.fs.attributes(SFSYMBOL_BIN, "modification")

    if not src or not bin then
        return false
    end

    return src > bin
end

local function ensureExporter()
    if not needsRebuild() then
        return true
    end

    if not fileExists(SWIFT_SOURCE) then
        hs.alert.show("Aural: sfsymbol_export.swift not found")
        return false
    end

    hs.alert.show("Compiling SF Symbol exporter...")

    local cmd = string.format(
        'swiftc %q -o %q',
        SWIFT_SOURCE,
        SFSYMBOL_BIN
    )

    local stdout, ok, _, rc = hs.execute(cmd .. " 2>&1", true)

    if ok and rc == 0 and fileExists(SFSYMBOL_BIN) then
        return true
    end

    print(stdout or "")

    hs.alert.show("Failed to compile SF Symbol exporter")
    return false
end

local exporterReady = ensureExporter()

-- ── SF Symbol per device category — tweak freely ──
local SYMBOLS = {
   airpods    = "airpods",
   bluetooth  = "earbuds",
   speakers   = "hifispeaker.fill",
   headphones = "headphones",
   mac        = "laptopcomputer",
   default    = "speaker.wave.2.fill",
}

-- ── Icon generation / caching ──
local VARIANTS = {
   menubar = { pointSize = 18, color = "template" },
   hud     = { pointSize = 44, color = "white" },
}

-- IMPORTANT: only successfully-loaded hs.image objects are cached.
-- A failed render (nil image) is never cached, so the next call retries
-- generation instead of permanently serving a blank/missing icon.
local iconCache = {}

local function ensureIcon(category, variant)
   local cacheKey = category .. ":" .. variant
   if iconCache[cacheKey] then return iconCache[cacheKey] end

   local path = ICON_DIR .. category .. "-" .. variant .. ".png"
   local f = io.open(path, "r")
   local fileWasPresent = f ~= nil
   if f then
       f:close()
   end

   if not fileWasPresent then
       local spec = VARIANTS[variant]
       local symbolName = SYMBOLS[category] or SYMBOLS.default
       local cmd = string.format(
           "%q %q %d %q %s 2>&1",
           SFSYMBOL_BIN, symbolName, spec.pointSize, path, spec.color
       )
       local handle = io.popen(cmd)
       local output = handle and handle:read("*a") or ""
       local ok = handle and handle:close()
       if not ok then
           local detail = output ~= "" and (" — " .. output:gsub("%s+$", "")) or " (no output — check the binary exists and is executable)"
           hs.alert.show("Aural: couldn't render " .. symbolName .. detail)
           log("icon render failed for", cacheKey, detail)
           return nil -- do not cache a failure
       end
   end

   local img = hs.image.imageFromPath(path)
   if not img then
       log("hs.image.imageFromPath returned nil for", path, "— not caching, will retry next time")
       return nil -- do not cache a failure
   end

   iconCache[cacheKey] = img
   return img
end

-- Decide which icon category best represents a device
local function categoryForDevice(dev)
   if not dev then return "default" end

   local ok, name = pcall(function() return dev:name() end)
   name = ok and name and name:lower() or ""

   local ok2, transport = pcall(function() return dev:transportType() end)
   transport = ok2 and transport and transport:lower() or ""

   if name:find("airpods") then
       return "airpods"
   elseif transport:find("bluetooth") then
       return "bluetooth"
   elseif name:find("headphone") or name:find("headset") then
       return "headphones"
   elseif name:find("speaker") then
       return "speakers"
   elseif transport:find("built") then
       return "mac"
   end

   return "default"
end

-- Safely get volume string (returns nil if unsupported)
local function getVolumeString(dev)
    if not dev then return nil end
    local ok, vol = pcall(function() return dev:volume() end)
    if not ok or type(vol) ~= "number" then return nil end

    local mutedOk, muted = pcall(function() return dev:muted() end)
    if mutedOk and muted then
        return "Muted"
    end

    return math.floor(vol) .. "%"
end

-- Safely get mute state (returns false if unsupported)
local function isMuted(dev)
    if not dev then return false end
    local ok, muted = pcall(function() return dev:muted() end)
    if not ok then return false end
    return muted == true
end

-- Some devices (notably virtual ones left behind by apps like Zoom after
-- they exit) stay in hs.audiodevice.allOutputDevices() even though macOS's
-- own Sound menu no longer lists them as real outputs. Trying to switch to
-- one silently fails. A device with 0 output channels is our best signal
-- that it's a dead/torn-down device, so we filter those out everywhere.
-- UIDs of devices that have failed a verified switch 3 times in this
-- Hammerspoon session. Populated by setDefaultOutputVerified below.
aural.deadDeviceUIDs = {}

local function isUsableOutputDevice(dev)
    if not dev then return false end
    if (aural.deadDeviceUIDs[dev:uid()] or 0) > hs.timer.secondsSinceEpoch() then return false end
    local ok, channels = pcall(function() return dev:outputChannels() end)
    if not ok or type(channels) ~= "number" then
        -- If we can't tell, don't exclude it — better to attempt and let
        -- the verified-switch retry/alert logic catch a real failure.
        return true
    end
    return channels > 0
end

local function usableOutputDevices()
    local usable = {}
    for _, dev in ipairs(hs.audiodevice.allOutputDevices()) do
        if isUsableOutputDevice(dev) then
            table.insert(usable, dev)
        end
    end
    return usable
end

-- Compact HUD. Fixed element indices, reusable canvas, no delayed deletion race.
local W, H = 250, 76
local white = {white=1, alpha=0.96}
local function clamp(v, lo, hi) return math.max(lo, math.min(hi, v)) end
local function stopTimer(key)
    if aural[key] then aural[key]:stop(); aural[key] = nil end
end
local function hudFrame()
    local mb = aural.menubar:frame()
    local screen = hs.screen.mainScreen()
    if mb then
        for _, candidate in ipairs(hs.screen.allScreens()) do
            local f = candidate:fullFrame()
            local x, y = mb.x + mb.w/2, mb.y + mb.h/2
            if x >= f.x and x < f.x+f.w and y >= f.y and y < f.y+f.h then
                screen = candidate; break
            end
        end
    end
    local f = screen:fullFrame()
    local x = mb and mb.x + mb.w/2 - W/2 or f.x + (f.w-W)/2
    local y = mb and mb.y + mb.h + 6 or screen:frame().y + 6
    return {x=clamp(x,f.x+4,f.x+f.w-W-4), y=clamp(y,f.y+4,f.y+f.h-H-4), w=W,h=H}
end
function aural.hideHUD()
    stopTimer("hudTimer")
    if aural.hud then aural.hud:hide() end
    aural.hudVisible = false
end
function aural.updateHUD(category, deviceName, volumeText)
    if not aural.config.hudEnabled then return end
    local icon = ensureIcon(category, "hud")
    local volume = tonumber((volumeText or ""):match("^(%d+)%%$"))
    local muted = volumeText == "Muted"
    local fraction = volume and clamp(volume/100,0,1) or 0
    local barVisible = volume ~= nil or muted
    local canvas = aural.hud
    if not canvas then
        canvas = hs.canvas.new(hudFrame())
        aural.hud = canvas
        canvas:level(hs.canvas.windowLevels.overlay)
        canvas:clickActivating(false)
        canvas:appendElements(
            {type="rectangle", action="fill", fillColor={white=0.10,alpha=0.94}, roundedRectRadii={xRadius=16,yRadius=16}},
            {type="text", text="♪", textSize=25, textColor=white, textAlignment="center", frame={x=12,y=21,w=36,h=36}},
            {type="text", text="", textSize=13, textColor=white, frame={x=59,y=15,w=130,h=20}},
            {type="text", text="", textSize=12, textColor=white, textAlignment="right", frame={x=190,y=15,w=47,h=20}},
            {type="rectangle", action="fill", fillColor={white=1,alpha=0.18}, roundedRectRadii={xRadius=3,yRadius=3}, frame={x=60,y=48,w=176,h=6}},
            {type="rectangle", action="fill", fillColor=white, roundedRectRadii={xRadius=3,yRadius=3}, frame={x=60,y=48,w=1,h=6}}
        )
    end
    if not aural.hudVisible then canvas:frame(hudFrame()) end
    if aural.hudCategory ~= category or aural.hudIcon ~= icon then
        canvas[2] = icon and {type="image",image=icon,frame={x=12,y=20,w=36,h=36}}
            or {type="text",text="♪",textSize=25,textColor=white,textAlignment="center",frame={x=12,y=21,w=36,h=36}}
        aural.hudCategory, aural.hudIcon = category, icon
    end
    canvas[3].text = deviceName or "Audio output"
    canvas[4].text = volumeText or "Fixed"
    canvas[5].action = barVisible and "fill" or "skip"
    canvas[6].action = fraction > 0 and "fill" or "skip"
    canvas[6].frame = {x=60,y=48,w=math.max(1,176*fraction),h=6}
    if not aural.hudVisible then canvas:show(); aural.hudVisible = true end
    stopTimer("hudTimer")
    aural.hudTimer = hs.timer.doAfter(aural.config.hudDuration, aural.hideHUD)
end
aural.showHUD = aural.updateHUD

-- Audio state and icon caching.
aural.menubar = hs.menubar.new()
local scrollState = {}
local function readVolume(dev)
    local ok, v = pcall(function() return dev:volume() end)
    if ok and type(v)=="number" then return v end
end
local function showDevice(dev)
    if dev then aural.updateHUD(categoryForDevice(dev),dev:name(),getVolumeString(dev)) end
end
function aural.updateIcon(silent)
    if not aural.menubar then return end
    local dev = hs.audiodevice.defaultOutputDevice()
    local uid = dev and dev:uid() or nil
    local muted = isMuted(dev)
    local category = categoryForDevice(dev)
    local icon = ensureIcon(category,"menubar")
    if icon and icon ~= aural.currentIcon then
        aural.menubar:setIcon(icon,true); aural.currentIcon = icon
    elseif not icon and not aural.currentIcon then
        aural.menubar:setTitle("♪")
    end
    if icon then aural.menubar:setTitle("") end
    local tooltip = dev and ("Aural — "..dev:name()) or "Aural"
    if tooltip ~= aural.tooltip then aural.menubar:setTooltip(tooltip); aural.tooltip=tooltip end
    local changed = uid ~= aural.lastDeviceUID or muted ~= aural.lastMuted
    if uid ~= aural.lastDeviceUID then scrollState = {} end
    aural.lastDeviceUID, aural.lastMuted = uid, muted
    if changed and not silent then showDevice(dev) end
end

-- Verified switching: a newer request cancels older retries.
local switchGeneration = 0
local pendingUID
local function setDefaultOutputVerified(dev)
    if not dev then return end
    stopTimer("switchTimer")
    switchGeneration = switchGeneration + 1
    local generation, uid = switchGeneration, dev:uid()
    pendingUID = uid
    local function attempt(n)
        if generation ~= switchGeneration then return end
        local target
        for _, d in ipairs(hs.audiodevice.allOutputDevices()) do
            if d:uid()==uid then target=d; break end
        end
        if target then pcall(function() target:setDefaultOutputDevice() end) end
        aural.switchTimer = hs.timer.doAfter(0.12,function()
            if generation ~= switchGeneration then return end
            local now = hs.audiodevice.defaultOutputDevice()
            if now and now:uid()==uid then
                pendingUID=nil; aural.deadDeviceUIDs[uid]=nil; aural.updateIcon()
            elseif n<3 then attempt(n+1)
            else
                pendingUID=nil
                aural.deadDeviceUIDs[uid]=hs.timer.secondsSinceEpoch()+30
                hs.alert.show("Aural: couldn't switch to "..dev:name())
                aural.updateIcon()
            end
        end)
    end
    attempt(1)
end
local function cycleToNext()
    local devices=usableOutputDevices()
    if #devices==0 then return end
    local current=hs.audiodevice.defaultOutputDevice()
    local uid=pendingUID or (current and current:uid())
    local index=0
    for i,dev in ipairs(devices) do if dev:uid()==uid then index=i; break end end
    setDefaultOutputVerified(devices[index % #devices + 1])
end
local function buildMenu()
    local current=hs.audiodevice.defaultOutputDevice()
    local items={}
    for _,dev in ipairs(usableOutputDevices()) do
        items[#items+1]={title=dev:name(), image=ensureIcon(categoryForDevice(dev),"menubar"),
            checked=current~=nil and current:uid()==dev:uid(), fn=function() setDefaultOutputVerified(dev) end}
    end
    items[#items+1]={title="-"}
    items[#items+1]={title="Refresh",fn=function() aural.deadDeviceUIDs={}; aural.updateIcon() end}
    local prefs={}
    for _,entry in ipairs({{"Show HUD","hudEnabled"},{"Ignore momentum","ignoreMomentum"},{"Invert scroll direction","invertScroll"}}) do
        local label,key=entry[1],entry[2]
        prefs[#prefs+1]={title=label,checked=aural.config[key],fn=function() aural.setPreference(key,not aural.config[key]) end}
    end
    local speeds={}
    for _,v in ipairs({0.10,0.20,0.30,0.50,0.75,1.0}) do
        local value=v
        speeds[#speeds+1]={title=string.format("%.2f",value),checked=aural.config.scrollSensitivity==value,
            fn=function() aural.setPreference("scrollSensitivity",value) end}
    end
    prefs[#prefs+1]={title="Scroll sensitivity",menu=speeds}
    prefs[#prefs+1]={title="Reset preferences",fn=aural.resetPreferences}
    items[#items+1]={title="Preferences",menu=prefs}
    return items
end
aural.menubar:setClickCallback(cycleToNext)

-- Linear input, fractional carry, and safe unmute. No fixed step.
local function adjustVolume(change)
    local dev=hs.audiodevice.defaultOutputDevice()
    if not dev then return end
    local vol=readVolume(dev)
    if vol==nil then showDevice(dev); return end
    local uid, now=dev:uid(),hs.timer.secondsSinceEpoch()
    local muted=isMuted(dev)
    if muted then
        scrollState={}
        -- Never restore a potentially loud pre-mute level.
        if change<=0 then showDevice(dev); return end
        local ok,result=pcall(function() return dev:setVolume(0) end)
        if not ok or not result then return end
        local zero=readVolume(dev)
        if zero==nil or zero>0.01 then return end
        ok,result=pcall(function() return dev:setMuted(false) end)
        if not ok or not result then return end
        vol=0
    end
    local target=vol
    if scrollState.uid==uid and now-scrollState.time<0.5 and math.abs(vol-scrollState.actual)<0.01 then
        target=scrollState.target
    end
    target=clamp(target+change,0,100)
    if math.abs(target-vol)>=0.01 then
        local ok,result=pcall(function() return dev:setVolume(target) end)
        if not ok or not result then scrollState={}; log("volume write failed"); showDevice(dev); return end
    end
    local actual=readVolume(dev) or vol
    scrollState={uid=uid,time=now,target=target,actual=actual}
    aural.lastMuted=isMuted(dev)
    showDevice(dev)
end
local types=hs.eventtap.event.types
local props=hs.eventtap.event.properties
local function property(event,key)
    local p=props[key]
    return p and event:getProperty(p) or 0
end
local function overMenubar(loc)
    local f=aural.menubar:frame()
    return f and loc.x>=f.x and loc.x<=f.x+f.w and loc.y>=f.y and loc.y<=f.y+f.h
end
aural.rightClickWatcher=hs.eventtap.new({types.rightMouseUp,types.scrollWheel},function(event)
    local kind=event:getType()
    if kind==types.scrollWheel then
        if not overMenubar(hs.mouse.absolutePosition()) then return false end
        if aural.config.ignoreMomentum and property(event,"scrollWheelEventMomentumPhase")~=0 then return true end
        local continuous=property(event,"scrollWheelEventIsContinuous")~=0
        local delta, sensitivity
        if continuous then
            delta=property(event,"scrollWheelEventPointDeltaAxis1")
            if delta==0 then delta=property(event,"scrollWheelEventFixedPtDeltaAxis1") end
            sensitivity=aural.config.scrollSensitivity
        else
            delta=property(event,"scrollWheelEventFixedPtDeltaAxis1")
            if delta==0 then delta=property(event,"scrollWheelEventDeltaAxis1") end
            sensitivity=aural.config.lineSensitivity
        end
        if delta==0 then
            delta=property(event,"scrollWheelEventPointDeltaAxis1")
            sensitivity=aural.config.scrollSensitivity
        end
        if delta==0 then return false end
        adjustVolume(delta*sensitivity*(aural.config.invertScroll and 1 or -1))
        return true
    elseif kind==types.rightMouseUp and overMenubar(event:location()) then
        local f=aural.menubar:frame()
        if not f then return false end
        aural.menubar:setMenu(buildMenu())
        aural.menubar:popupMenu(hs.geometry.point(f.x,f.y+f.h))
        aural.menubar:setMenu(nil)
        return true
    end
    return false
end)
aural.rightClickWatcher:start()

-- Coalesce audio notifications, including rapid volume updates.
hs.audiodevice.watcher.setCallback(function(event)
    log("CoreAudio",event)
    if not aural.audioTimer then
        aural.audioTimer=hs.timer.doAfter(0.06,function()
            aural.audioTimer=nil; aural.updateIcon()
        end)
    end
end)
hs.audiodevice.watcher.start()
function aural.stop()
    switchGeneration=switchGeneration+1
    for _,key in ipairs({"hudTimer","switchTimer","audioTimer"}) do stopTimer(key) end
    if aural.rightClickWatcher then aural.rightClickWatcher:stop() end
    hs.audiodevice.watcher.stop()
    if aural.hud then aural.hud:delete(); aural.hud=nil end
    if aural.menubar then aural.menubar:delete(); aural.menubar=nil end
end
aural.updateIcon(true)
_G.aural=aural
return aural
