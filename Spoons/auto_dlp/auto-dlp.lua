-- Auto-dlp by @motionkartik | V2.4
-- Hammerspoon Lua; download only media you have permission to save.
local HOME = os.getenv('HOME')
local DOWNLOAD_DIR = HOME .. '/Downloads/Auto-dlp'
local WORK_ROOT = DOWNLOAD_DIR .. '/.work'
local STATE = HOME .. '/Library/Application Support/Hammerspoon/auto-dlp-v2.json'
local MAX_DOWNLOADS, MAX_CONVERSIONS, MAX_PER_HOST = 3, 1, 2
local MAX_ATTEMPTS, STALL_SECONDS, MERGE_SECONDS = 3, 180, 900
local USE_HW_ENCODER = true
local FRAGMENTS, COOKIE_TTL, MAX_HISTORY = 8, 86400, 2000
local COOKIE_BROWSER, MIN_FREE_KB = 'chrome', 1024*1024
local VT_QUALITY, X264_CRF = 65, 20
local OPEN = '/usr/bin/open'
local menubar, clipboardWatcher, rightClickWatcher, cleanupTimer
local dialogWebview, dialogController, popupWatcher
local closePopup, openPopup
local mode, profile = 'idle', 'Editing'
local MODES = {'idle','video','audio'}
local ICONS = {idle='⏸',video='▶',audio='♪'}
local MODE_LABELS = {idle='Idle',video='Video',audio='Audio'}
local MODE_MESSAGES = {idle='Clipboard monitoring paused',video='New links will download as Video',audio='New links will download as Audio'}
local lastMenu = {}
local jobs, queue, postqueue, failed, active = {}, {}, {}, {}, {}
local qHead, qTail, pHead, pTail = 1, 0, 1, 0
local function pushDownload(j) qTail=qTail+1; queue[qTail]=j end
local function pushPost(j) pTail=pTail+1; postqueue[pTail]=j end
local history, cookieHosts, hostCooldown, identities = {}, {}, {}, {}
local seq, stopped, maintenance = 0, false, false
local processQueue, updateMenu, enqueue, cancelSlot
local function shorten(s,n) s=tostring(s or ''); return #s<=n and s or s:sub(1,n-1)..'…' end
local function openPath(...) local t=hs.task.new(OPEN,function() end,{...}); if t then t:start() end end
local function redact(s)
  return tostring(s or ''):gsub('https?://[^%s]+','[URL]'):gsub('[Cc]ookie[^\n]*','[cookie detail redacted]')
end
local function log(s) print('Auto-dlp: '..redact(s)) end
local function read(path) local f=io.open(path,'rb'); if not f then return nil end; local v=f:read('*a'); f:close(); return v end
local function decode(s) local ok,v=pcall(hs.json.decode,s or ''); if ok then return v end end
local function exists(p) local a=p and hs.fs.attributes(p); return a and a.mode=='file' and a.size>0 end
local function mkdir(p)
  local kind=hs.fs.attributes(p,'mode'); if kind then return kind=='directory' end
  local parent=p:match('^(.*)/[^/]+$'); if parent and parent~='' and not mkdir(parent) then return false end
  return hs.fs.mkdir(p)
end
local function discover(name)
  for _,d in ipairs({'/opt/homebrew/bin','/usr/local/bin',HOME..'/.local/bin','/usr/bin'}) do
    local p=d..'/'..name; if hs.fs.attributes(p,'mode')=='file' then return p end
  end
  for d in (os.getenv('PATH') or ''):gmatch('[^:]+') do
    if d:sub(1,1)=='/' and hs.fs.attributes(d..'/'..name,'mode')=='file' then return d..'/'..name end
  end
end
local deps={}
local function discoverAll() for _,n in ipairs({'yt-dlp','ffmpeg','ffprobe','node','deno','brew'}) do deps[n]=discover(n) end end
discoverAll()
local function saveState()
  local ok,data=pcall(hs.json.encode,{history=history,cookies=cookieHosts,profile=profile})
  if not ok or not data then return end
  local f=io.open(STATE..'.tmp','w'); if not f then return end
  f:write(data); f:close(); if not os.rename(STATE..'.tmp',STATE) then log('State write failed') end
end
local saved=decode(read(STATE)); if type(saved)~='table' then saved={} end
if type(saved.history)=='table' then history=saved.history end
if type(saved.cookies)=='table' then cookieHosts=saved.cookies end
if saved.profile=='Fast' or saved.profile=='Original' or saved.profile=='Editing' then profile=saved.profile end
local domains={'youtube.com','youtu.be','instagram.com','facebook.com','fb.watch','x.com','twitter.com','tiktok.com','vimeo.com','pinterest.com'}
local function host(url)
  local h=url:match('^https?://([^/%?#]+)'); if not h or h:find('@',1,true) then return nil end
  h=h:lower():gsub(':%d+$',''); return h
end
local function domain(url)
  local h=host(url); if not h then return nil end
  for _,d in ipairs(domains) do if h==d or h:sub(-#d-1)=='.'..d then return d end end
end
local function hostKey(url)
  local d=domain(url) or host(url) or 'unknown'
  if d=='youtu.be' then return 'youtube.com' elseif d=='twitter.com' then return 'x.com' elseif d=='fb.watch' then return 'facebook.com' end; return d
end
local function normalize(url)
  local d=domain(url)
  if d=='youtube.com' or d=='youtu.be' then
    local id=url:match('[?&]v=([%w_-]+)') or url:match('/shorts/([%w_-]+)') or url:match('/live/([%w_-]+)') or (d=='youtu.be' and url:match('youtu%.be/([%w_-]+)'))
    if id and #id==11 then return 'https://www.youtube.com/watch?v='..id end
  elseif d=='instagram.com' then
    local id=url:match('/reel/([%w_-]+)') or url:match('/p/([%w_-]+)') or url:match('/tv/([%w_-]+)')
    if id then return 'instagram:'..id end
  elseif d=='x.com' or d=='twitter.com' then
    local id=url:match('/status/(%d+)'); if id then return 'twitter:'..id end
  end
  return url
end
local function keyFor(url,a,p) return (a and 'audio' or p)..'|'..normalize(url) end
local function historyHit(k)
  local v=history[k]; if type(v)=='table' and exists(v.path) then return true end
  history[k]=nil; return false
end
local function record(k,path) history[k]={path=path,time=os.time()} end
local function trimHistory()
  local keys={}; for k,v in pairs(history) do if type(v)=='table' then keys[#keys+1]={k=k,t=v.time or 0} else history[k]=nil end end
  table.sort(keys,function(a,b) return a.t>b.t end); for i=MAX_HISTORY+1,#keys do history[keys[i].k]=nil end
end
-- ── Custom notifications ──
-- Aural-style canvas panels shown under the menubar icon. Unlike hs.notify,
-- these can carry clickable buttons. One notification shows at a time; the
-- rest queue up. Buttons are canvas rectangles with per-element mouse
-- tracking, dispatched through hs.canvas:mouseCallback.
local NOTIF_WIDTH   = 340
local NOTIF_PAD     = 14
local NOTIF_ICON    = 48
local NOTIF_BASE    = 90
local NOTIF_BTN_H   = 30
local NOTIF_BTN_GAP = 8

local notifyQueue    = {}
local currentNotif   = nil
local notifCanvas    = nil
local notifTimer     = nil
local notifTickTimer = nil
local notifButtons   = {}   -- button id -> callback

local function stopNotifTimers()
  if notifTimer then notifTimer:stop(); notifTimer = nil end
  if notifTickTimer then notifTickTimer:stop(); notifTickTimer = nil end
end

local showNextNotification

local function dismissNotification(instant)
  stopNotifTimers()
  if notifCanvas then
      local c = notifCanvas
      notifCanvas = nil
      if instant then
          -- Replacing/clearing right now: kill the old panel immediately so
          -- the next one can take its place without a wait or overlap.
          pcall(function() c:delete() end)
      else
          c:hide(0.15)
          hs.timer.doAfter(0.25, function() pcall(function() c:delete() end) end)
      end
  end
  currentNotif = nil
  notifButtons = {}
  if showNextNotification then
      hs.timer.doAfter(0.05, showNextNotification)
  end
end

-- Remove any queued or currently-showing notification with a matching tag.
local function dismissTagged(tag)
  local kept = {}
  for _, spec in ipairs(notifyQueue) do
      if spec.tag ~= tag then table.insert(kept, spec) end
  end
  notifyQueue = kept
  if currentNotif and currentNotif.tag == tag then
      dismissNotification()
  end
end

local function safeDynamicText(spec)
  if spec.dynamicText then
      local ok, text = pcall(spec.dynamicText)
      if ok then return text end
  end
  return spec.message or ""
end

showNextNotification = function()
  if stopped then return end
  if notifCanvas or dialogWebview then return end

  local spec = table.remove(notifyQueue, 1)
  if not spec then currentNotif = nil; return end

  currentNotif = spec
  notifButtons = {}

  local buttons    = spec.buttons or {}
  local hasButtons = #buttons > 0
  local height     = NOTIF_BASE + (hasButtons and (NOTIF_BTN_H + 12) or 0)

  local screenFrame = hs.screen.mainScreen():frame()
  local x, y
  local ok, mbFrame = pcall(function() return menubar and menubar:frame() end)

  if ok and mbFrame then
      x = mbFrame.x + (mbFrame.w / 2) - (NOTIF_WIDTH / 2)
      y = mbFrame.y + mbFrame.h + 6
  else
      x = screenFrame.x + (screenFrame.w - NOTIF_WIDTH) / 2
      y = screenFrame.y + 44
  end

  x = math.max(screenFrame.x + 8, math.min(x, screenFrame.x + screenFrame.w - NOTIF_WIDTH - 8))
  y = math.max(screenFrame.y, y)

  local canvas = hs.canvas.new({ x = x, y = y, w = NOTIF_WIDTH, h = height })

  canvas:appendElements({
      type = "rectangle",
      action = "fill",
      fillColor = { white = 0.08, alpha = 0.94 },
      strokeColor = { white = 0.35, alpha = 0.5 },
      strokeWidth = 1,
      roundedRectRadii = { xRadius = 16, yRadius = 16 },
  })

  canvas:appendElements({
      type = "text",
      text = spec.icon or "•",
      textSize = 30,
      textColor = { white = 1, alpha = 1 },
      textAlignment = "center",
      frame = { x = NOTIF_PAD, y = NOTIF_PAD + 2, w = NOTIF_ICON, h = NOTIF_ICON },
  })

  local CLOSE_SIZE = 20

  canvas:appendElements({
      type = "text",
      text = spec.title or "",
      textSize = 15,
      textColor = { white = 1, alpha = 1 },
      textAlignment = "left",
      textLineBreak = "truncateTail",
      frame = { x = NOTIF_PAD + NOTIF_ICON + 10, y = NOTIF_PAD + 2,
                w = NOTIF_WIDTH - NOTIF_PAD * 2 - NOTIF_ICON - 10 - CLOSE_SIZE - 6, h = 22 },
  })

  -- Small "x" close control, top-right corner. Tracked like the action
  -- buttons but wired directly to dismissNotification (no spec.fn), so it
  -- always just closes the panel rather than triggering the notif's action.
  canvas:appendElements({
      type = "rectangle",
      action = "fill",
      id = "closeBtn",
      trackMouseUp = true,
      trackMouseEnterExit = true,
      fillColor = { white = 1, alpha = 0 },
      roundedRectRadii = { xRadius = 6, yRadius = 6 },
      frame = { x = NOTIF_WIDTH - NOTIF_PAD - CLOSE_SIZE, y = NOTIF_PAD - 4,
                w = CLOSE_SIZE, h = CLOSE_SIZE },
  })

  canvas:appendElements({
      type = "text",
      text = "✕",
      textSize = 12,
      textColor = { white = 0.85, alpha = 1 },
      textAlignment = "center",
      frame = { x = NOTIF_WIDTH - NOTIF_PAD - CLOSE_SIZE, y = NOTIF_PAD - 3,
                w = CLOSE_SIZE, h = CLOSE_SIZE },
  })

  local textW = NOTIF_WIDTH - NOTIF_PAD * 2 - NOTIF_ICON - 10
  canvas:appendElements({
      type = "text",
      id = "message",
      text = safeDynamicText(spec),
      textSize = 12,
      textColor = { white = 0.78, alpha = 1 },
      textAlignment = "left",
      textLineBreak = "wordWrap",
      frame = { x = NOTIF_PAD + NOTIF_ICON + 10, y = NOTIF_PAD + 26, w = textW, h = 42 },
  })

  if hasButtons then
      local btnY   = NOTIF_BASE
      local xRight = NOTIF_WIDTH - NOTIF_PAD

      for i = #buttons, 1, -1 do
          local b     = buttons[i]
          local label = b.label or "OK"
          local bw    = math.max(66, math.floor(#label * 8.5) + 22)
          local bx    = xRight - bw
          local id    = "btn_" .. i

          notifButtons[id] = b.fn

          canvas:appendElements({
              type = "rectangle",
              action = "fill",
              id = id,
              trackMouseUp = true,
              trackMouseEnterExit = true,
              fillColor = { white = 1, alpha = 0.14 },
              roundedRectRadii = { xRadius = 8, yRadius = 8 },
              frame = { x = bx, y = btnY, w = bw, h = NOTIF_BTN_H },
          })

          -- The label has no mouse tracking, so clicks over it fall through
          -- to the rectangle beneath and still fire the button callback.
          canvas:appendElements({
              type = "text",
              text = label,
              textSize = 13,
              textColor = { white = 1, alpha = 1 },
              textAlignment = "center",
              frame = { x = bx, y = btnY + 5, w = bw, h = NOTIF_BTN_H - 8 },
          })

          xRight = bx - NOTIF_BTN_GAP
      end
  end

  canvas:mouseCallback(function(c, message, id, _x, _y)
      if type(id) ~= "string" then return end

      if id == "closeBtn" then
          if message == "mouseEnter" then
              pcall(function() c[id].fillColor = { white = 1, alpha = 0.18 } end)
          elseif message == "mouseExit" then
              pcall(function() c[id].fillColor = { white = 1, alpha = 0 } end)
          elseif message == "mouseUp" then
              dismissNotification()
          end
          return
      end

      if message == "mouseEnter" then
          pcall(function() c[id].fillColor = { white = 1, alpha = 0.26 } end)
      elseif message == "mouseExit" then
          pcall(function() c[id].fillColor = { white = 1, alpha = 0.14 } end)
      elseif message == "mouseUp" then
          local fn = notifButtons[id]
          dismissNotification()
          if fn then fn() end
      end
  end)

  canvas:level(hs.canvas.windowLevels.overlay)
  canvas:clickActivating(false)
  canvas:show(0.12)
  notifCanvas = canvas

  if spec.dynamicText then
      notifTickTimer = hs.timer.doEvery(1, function()
          if notifCanvas and currentNotif == spec then
              pcall(function() notifCanvas["message"].text = safeDynamicText(spec) end)
          end
      end)
  end

  notifTimer = hs.timer.doAfter(spec.duration or 8, dismissNotification)
end

local function notify(spec)
  if stopped then return end
  -- Rapid repeats with the same tag (e.g. clicking through modes back-to-back)
  -- should not queue up behind each other. If one with this tag is already
  -- showing, drop it instantly and let the newest take its place.
  if spec.tag and currentNotif and currentNotif.tag == spec.tag then
      local kept = {}
      for _, s in ipairs(notifyQueue) do
          if s.tag ~= spec.tag then table.insert(kept, s) end
      end
      notifyQueue = kept
      dismissNotification(true)
  end

  table.insert(notifyQueue, spec)
  if not notifCanvas then showNextNotification() end
end

-- Engine. File-based yt-dlp result protocol avoids late streaming callback races.
local function cleanup(j)
  if j.dir and j.dir:sub(1,#WORK_ROOT+1)==WORK_ROOT..'/' then
    local t=hs.task.new('/bin/rm',function() end,{'-rf',j.dir}); if t then t:start() end
  end
end
local function taskStart(path,args,done,stream)
  if not path then return nil end
  local ok,t=pcall(function() if stream then return hs.task.new(path,done,stream,args) else return hs.task.new(path,done,args) end end)
  if not ok or not t then return nil end
  local good,result=pcall(function() return t:start() end)
  if not good or not result then return nil end
  if stream then pcall(function() t:closeInput() end) end
  return t
end
-- A separate process group lets cancellation include yt-dlp's FFmpeg/JS children.
-- On systems without the macOS system Perl, fall back to direct task termination.
local GROUP_WRAPPER = [[use POSIX (); POSIX::setpgid(0,0) or die "setpgid: $!"; exec @ARGV or die "exec: $!"]]
local function signalTask(j,force)
  local t=j.task; if not t then return end
  local ok,pid=pcall(function() return t:pid() end)
  if j.grouped and ok and type(pid)=='number' and pid>1 then
    -- Check group membership before sending a signal to a negative PID.
    local script=[[my ($sig,$pid)=@ARGV; if (getpgrp($pid)==$pid) { kill $sig,-$pid } else { kill $sig,$pid }]]
    taskStart('/usr/bin/perl',{'-e',script,force and 'KILL' or 'TERM',tostring(pid)},function() end)
  elseif force and ok and type(pid)=='number' and pid>1 then
    taskStart('/bin/kill',{'-KILL',tostring(pid)},function() end)
  else pcall(function() t:terminate() end) end
  if not force then j.stopRequested=hs.timer.secondsSinceEpoch() end
end
local function releaseIdentity(j) if j.identity and identities[j.identity]==j then identities[j.identity]=nil end end
local function removeJob(j) active[j.id]=nil; if jobs[j.key]==j then jobs[j.key]=nil end; releaseIdentity(j) end
local function retryJob(j)
  if failed[j.id]~=j then return end
  if enqueue(j.url,j.audio,true,j.profile,j) then failed[j.id]=nil; updateMenu() end
end
local function fail(j,reason)
  removeJob(j); j.stage='failed'; j.reason=shorten(redact(reason),120); failed[j.id]=j
  log(j.reason)
  if not stopped then notify({icon='❌',title='Download Failed',message=j.reason,duration=10,buttons={{label='Retry',fn=function() retryJob(j) end}}}); processQueue() end
end
local completedBatch, completionTimer={},nil
local function complete(j,path)
  record(j.key,path); if j.identity then record(j.identity,path) end; trimHistory(); saveState()
  removeJob(j); cleanup(j)
  completedBatch[#completedBatch+1]=path
  if not completionTimer then completionTimer=hs.timer.doAfter(0.8,function()
    completionTimer=nil; local files=completedBatch; completedBatch={}
    if stopped then return end
    local p=files[1]; local buttons=#files==1 and {{label='Show in Finder',fn=function() openPath('-R',p) end},{label='Open',fn=function() openPath(p) end}} or {{label='Open Folder',fn=function() openPath(DOWNLOAD_DIR) end}}
    notify({icon='✅',title=#files==1 and 'Download Complete' or (#files..' Downloads Complete'),message=#files==1 and p:match('[^/]+$') or 'Saved to Auto-dlp',buttons=buttons})
  end) end
  processQueue()
end
local function publish(j,p,outputName)
  local name=outputName or p:match('[^/]+$'); local base,ext=name:match('^(.*)(%.[^%.]+)$'); base=base or name; ext=ext or ''
  local dest=DOWNLOAD_DIR..'/'..name; local n=0
  while hs.fs.attributes(dest) do n=n+1; dest=DOWNLOAD_DIR..'/'..base..'_'..n..ext end
  local ok,err=os.rename(p,dest); if not ok then return fail(j,'Final move failed; media retained in '..j.dir..': '..tostring(err)) end
  complete(j,dest)
end
-- Every stage has one owned task. Streaming completion waits for final callback,
-- with a bounded drain fallback; authoritative paths are read from disk.
local function run(j,path,args,onDone,onLine,timeout)
  local exited,drained,finished,code,out,err=false,false,false,nil,'',''
  local buffers={out='',err=''}; local errors={}; local drainTimer
  j.lastActivity=hs.timer.secondsSinceEpoch(); j.timeout=timeout or STALL_SECONDS; j.stalled=false; j.stopRequested=nil; j.forceSent=false
  j.grouped=path~=nil and hs.fs.attributes('/usr/bin/perl','mode')=='file' and path~='/bin/df'
  if j.grouped then local wrapped={'-e',GROUP_WRAPPER,path}; for _,v in ipairs(args) do wrapped[#wrapped+1]=v end; path,args='/usr/bin/perl',wrapped end
  local function feed(which,data)
    if not data or data=='' then return end
    local b=buffers[which]..data:gsub('\r','\n')
    while true do local n=b:find('\n',1,true); if not n then break end
      local line=b:sub(1,n-1); b=b:sub(n+1)
      if which=='err' and line~='' then errors[#errors+1]=line; if #errors>30 then table.remove(errors,1) end end
      if onLine and onLine(line)~=false then j.lastActivity=hs.timer.secondsSinceEpoch() end
    end
    buffers[which]=b:sub(-65536)
    if not onLine then j.lastActivity=hs.timer.secondsSinceEpoch() end
  end
  local function finish()
    if finished or not exited then return end; finished=true
    if drainTimer then drainTimer:stop() end
    if onLine then for _,b in pairs(buffers) do if b~='' then onLine(b) end end end
    j.task=nil
    if stopped then return end
    if j.cancelled then removeJob(j); j.stage='cancelled'; j.reason='Cancelled; scratch retained for retry'; failed[j.id]=j; processQueue(); return end
    onDone(code,out,(err or '')..'\n'..table.concat(errors,'\n')..'\n'..buffers.err)
  end
  local function exit(c,o,e)
    code,out,err=c,o or '',e or ''; exited=true
    if not onLine or drained then finish() else drainTimer=hs.timer.doAfter(1,finish) end
  end
  local function stream(t,o,e) if not finished then feed('out',o); feed('err',e); if not t then drained=true; if exited then finish() end end end; return true end
  j.task=taskStart(path,args,exit,onLine and stream or nil)
  if not j.task then finished=true; onDone(-1,'','Process launch failed') end
end
local function probe(j,p,cb)
  if not exists(p) then return cb(nil) end
  run(j,deps.ffprobe,{'-v','error','-show_entries','format=duration,format_name:stream=codec_type,codec_name,pix_fmt,duration','-of','json',p},function(c,o)
    local data=c==0 and not j.stalled and decode(o); local info={}
    if type(data)~='table' or type(data.streams)~='table' then return cb(nil) end
    info.duration=tonumber(data.format and data.format.duration); info.container=data.format and data.format.format_name or ''
    for _,s in ipairs(data.streams) do if s.codec_type=='video' and not info.video then info.video=s.codec_name; info.pix=s.pix_fmt elseif s.codec_type=='audio' and not info.audio then info.audio=s.codec_name end end
    if not (j.audio and info.audio or not j.audio and info.video) then return cb(nil) end
    cb(info)
  end,nil,60)
end
local function convert(j)
  j.stage='validating'; local p=j.path
  probe(j,p,function(info)
    if not info then return fail(j,'Media validation failed; source retained') end
    local vok=info.video=='h264' and (info.pix=='yuv420p' or info.pix=='yuvj420p'); local aok=not info.audio or info.audio=='aac'
    local mp4=p:lower():match('%.mp4$') and info.container:find('mp4',1,true)
    if j.audio or j.profile=='Original' or (vok and aok and mp4) then return publish(j,p) end
    local tmp=j.dir..'/converted.mp4'; j.stage='converting'; j.progress='Starting encoder'; local started=hs.timer.secondsSinceEpoch()
    local function encode(hw)
      os.remove(tmp); local args={'-y','-nostdin','-v','error','-progress','pipe:1','-stats_period','1','-i',p,'-map','0:v:0','-map','0:a?','-map_metadata','0','-map_chapters','0'}
      local function add(...) for _,v in ipairs({...}) do args[#args+1]=v end end
      if vok then add('-c:v','copy') elseif hw then add('-c:v','h264_videotoolbox','-q:v',tostring(VT_QUALITY),'-pix_fmt','yuv420p','-tag:v','avc1') else add('-c:v','libx264','-preset','fast','-crf',tostring(X264_CRF),'-pix_fmt','yuv420p') end
      if aok then add('-c:a','copy') else add('-c:a','aac','-b:a','192k') end
      add('-movflags','+faststart',tmp)
      local speed=''; local elapsed=0; local previousElapsed=-1; started=hs.timer.secondsSinceEpoch()
      run(j,deps.ffmpeg,args,function(c,_,e)
        if c~=0 or j.stalled then log(e); if hw and not vok then return encode(false) end; os.remove(tmp); notify({icon='⚠',title='Conversion Failed',message='Keeping validated original',duration=5}); return publish(j,p) end
        probe(j,tmp,function(v)
          if not v or v.video~='h264' or (info.audio and v.audio~='aac') or (v.audio and v.audio~='aac') or (info.duration and (not v.duration or v.duration+2<info.duration)) then return fail(j,'Converted output failed validation; source retained') end
          -- Keep source until the validated conversion has reached the final destination.
          local name=p:match('[^/]+$'):gsub('%.[^%.]+$','')..'.mp4'
          publish(j,tmp,name)
        end)
      end,function(line)
        local k,v=line:match('^([^=]+)=(.*)$'); if k=='speed' then speed=v elseif k=='out_time_us' then elapsed=(tonumber(v) or 0)/1000000 end
        if info.duration and info.duration>0 then local pct=math.min(100,elapsed/info.duration*100); local eta=elapsed>0 and math.max(0,(hs.timer.secondsSinceEpoch()-started)*(info.duration/elapsed-1)) or 0; j.progress=string.format('%.0f%% %s ETA %.0fs',pct,speed,eta) else j.progress=speed end
        if elapsed>previousElapsed then previousElapsed=elapsed; return true end
        return false
      end,STALL_SECONDS)
    end
    encode(USE_HW_ENCODER and not vok)
  end)
end
local function classify(e)
  e=e:lower()
  if e:find('no space left',1,true) or e:find('disk full',1,true) or e:find('permission denied',1,true) then return 'permanent' end
  if e:find('429',1,true) or e:find('too many requests',1,true) then return 'rate' end
  for _,s in ipairs({'login required','sign in','log in','authentication','cookies are required','use --cookies','private video','age-restricted','requires authentication','not logged in'}) do if e:find(s,1,true) then return 'auth' end end
  for _,s in ipairs({'timed out','timeout','connection reset','temporary failure','network is unreachable','http error 5','unable to download webpage','connection refused'}) do if e:find(s,1,true) then return 'network' end end
  return 'permanent'
end
local function retryLater(j,seconds)
  active[j.id]=nil; j.stage='waiting'; j.progress='Retry in '..seconds..'s'; j.ready=os.time()+seconds; pushDownload(j); processQueue()
end
local function download(j)
  j.stage='downloading'; j.progress='Starting'; j.lastPercent=nil; j.attempt=(j.attempt or 0)+1
  local result=j.dir..'/result.jsonl'; local identity=j.dir..'/identity.jsonl'; os.remove(result); os.remove(identity)
  local args={'--ignore-config','--no-playlist','--restrict-filenames','--continue','--part','--concurrent-fragments',tostring(FRAGMENTS),'--socket-timeout','20','--retries','5','--fragment-retries','5','--extractor-retries','3','--retry-sleep','http:exp=1:15','--retry-sleep','fragment:exp=1:10','--abort-on-unavailable-fragments','--no-quiet','--progress','--newline','--progress-delta','1','--progress-template','download:DLPPROG %(progress._percent_str)s %(progress._speed_str)s ETA %(progress._eta_str)s','--print-to-file','before_dl:%(.{extractor_key,id})j',identity,'--print-to-file','after_move:%(filepath)j',result,'--no-simulate','--ffmpeg-location',deps.ffmpeg:match('^(.*)/[^/]+$') or deps.ffmpeg,'--embed-metadata','-o',j.dir..'/%(title).150B_%(id)s.%(ext)s'}
  local function add(...) for _,v in ipairs({...}) do args[#args+1]=v end end
  if deps.deno then add('--js-runtimes','deno:'..deps.deno) elseif deps.node then add('--js-runtimes','node:'..deps.node) end
  if j.cookies then add('--cookies-from-browser',COOKIE_BROWSER) end
  if j.audio then add('-f','bestaudio/best','--extract-audio','--audio-format','mp3','--audio-quality','0')
  elseif j.profile=='Original' then add('-f','bv*+ba/b','--embed-chapters')
  else
    local cap=j.profile=='Fast' and '[height<=1080]' or ''
    add('-f','bv[vcodec^=avc1]'..cap..'+ba[acodec^=mp4a]/b[vcodec^=avc1][acodec^=mp4a]'..cap..'/bv[vcodec^=avc1]'..cap..'+ba/b[vcodec^=avc1]'..cap..'/bv*'..cap..'+ba/b'..cap..'/bv*+ba/b','--merge-output-format','mp4','--embed-chapters')
  end
  add('--',j.url)
  local function identify()
    if j.identity then return end
    local raw=read(identity); local d=raw and decode(raw:match('[^\n]+'))
    if type(d)=='table' and d.extractor_key and d.id then
      j.identity=(j.audio and 'audio' or j.profile)..'|id|'..tostring(d.extractor_key):lower()..'|'..tostring(d.id)
      if not j.manual and historyHit(j.identity) then j.duplicate=true; if j.task then signalTask(j,false) end
      elseif identities[j.identity] and identities[j.identity]~=j then j.duplicate=true; if j.task then signalTask(j,false) end
      else identities[j.identity]=j end
    end
  end
  run(j,deps['yt-dlp'],args,function(c,_,e)
    identify()
    if j.duplicate then
      -- The first job owns this media identity. Preserve scratch after early termination.
      removeJob(j); return processQueue()
    end
    if c~=0 or j.stalled then
      local kind=j.stalled and 'network' or classify(e)
      if kind=='auth' and j.cookies and not j.authTried then
        cookieHosts[j.host]=nil; saveState(); j.cookies=false; j.authTried=true; return retryLater(j,0)
      end
      if kind=='auth' and not j.cookies and not j.authTried then j.cookies=true; j.authTried=true; return retryLater(j,0) end
      if kind=='rate' then hostCooldown[j.host]=os.time()+60 end
      if (kind=='network' or kind=='rate') and j.attempt<MAX_ATTEMPTS then return retryLater(j,kind=='rate' and 60 or 2^j.attempt) end
      return fail(j,j.stalled and 'Download stalled' or e)
    end
    local raw=read(result); local paths={}; if raw then for line in raw:gmatch('[^\n]+') do local p=decode(line); if type(p)=='string' and p:sub(1,#j.dir+1)==j.dir..'/' and exists(p) then paths[#paths+1]=p end end end
    if #paths~=1 then return fail(j,'Expected one completed media file; scratch files retained') end
    if j.cookies and j.authTried then cookieHosts[j.host]=os.time()+COOKIE_TTL; saveState() end
    j.path=paths[1]; active[j.id]=nil; j.stage='postqueue'; j.progress=''; pushPost(j); processQueue()
  end,function(line)
    identify()
    local progress=line:match('^DLPPROG%s+(.+)')
    if progress then
      local pct=progress:match('([%d.]+)%%'); local old=j.lastPercent; j.lastPercent=pct; j.progress=progress
      j.timeout=STALL_SECONDS
      return not pct or pct~=old
    end
    if line:match('^%[Merger%]') or line:match('^%[ExtractAudio%]') or line:match('^%[Metadata%]') or line:match('^%[Fixup') then j.timeout=MERGE_SECONDS; j.progress='yt-dlp post-processing' end
    return line~=''
  end,STALL_SECONDS)
end
local function freeDisk(j,cb)
  run(j,'/bin/df',{'-Pk',DOWNLOAD_DIR},function(c,o)
    local avail=o:match('\n[^\n]+%s+(%d+)%s+%d+%%[^\n]*')
    if c~=0 or not tonumber(avail) then return cb(false,'Cannot determine available disk space') end
    cb(tonumber(avail)>=MIN_FREE_KB,'Less than 1 GiB free disk space')
  end,nil,30)
end
local scheduling=false
processQueue=function()
  if stopped or scheduling then return end; scheduling=true
  local dl,post,hosts=0,0,{}
  for _,j in pairs(active) do if j.worker=='download' then dl=dl+1; hosts[j.host]=(hosts[j.host] or 0)+1 else post=post+1 end end
  while not maintenance and post<MAX_CONVERSIONS and pHead<=pTail do
    local j=postqueue[pHead]; postqueue[pHead]=nil; pHead=pHead+1
    if j and not j.cancelled then post=post+1; j.worker='post'; active[j.id]=j; j.stage='disk check'; freeDisk(j,function(ok,e) if ok then convert(j) else fail(j,e) end end) end
  end
  if pHead>pTail then postqueue={}; pHead,pTail=1,0 end
  local i=qHead
  while not maintenance and dl<MAX_DOWNLOADS and i<=qTail do
    local j=queue[i]
    if not j or j.cancelled then queue[i]=nil
    elseif (j.ready or 0)<=os.time() and (hostCooldown[j.host] or 0)<=os.time() and (hosts[j.host] or 0)<MAX_PER_HOST then
      queue[i]=nil; dl=dl+1; hosts[j.host]=(hosts[j.host] or 0)+1; j.worker='download'; active[j.id]=j; j.stage='disk check'
      freeDisk(j,function(ok,e) if ok then download(j) else fail(j,e) end end)
    end
    i=i+1
  end
  while qHead<=qTail and not queue[qHead] do qHead=qHead+1 end
  if qHead>qTail then queue={}; qHead,qTail=1,0 end
  scheduling=false; updateMenu()
end
enqueue=function(url,a,manual,p,old)
  if stopped or not host(url) then return false end
  p=p or profile; local k=keyFor(url,a,p)
  if jobs[k] or (not manual and historyHit(k)) then return false end
  if not deps['yt-dlp'] or not deps.ffmpeg or not deps.ffprobe then notify({icon='⚠',title='Missing dependencies',message='Install yt-dlp, ffmpeg and ffprobe'}); return false end
  seq=seq+1
  local j={dir=old and old.dir or WORK_ROOT..'/'..hs.host.uuid(),url=url,audio=a,profile=p,key=k,host=hostKey(url),id=seq,manual=manual,attempt=0,authTried=false,ready=0,stage='queued'}
  j.cookies=(tonumber(cookieHosts[j.host]) or 0)>os.time()
  if not mkdir(j.dir) then notify({icon='⚠',title='Cannot create work folder',message='Check Downloads folder permissions'}); return false end
  jobs[k]=j
  if old and exists(old.path) then j.path=old.path; j.identity=old.identity; j.stage='postqueue'; pushPost(j) else pushDownload(j) end
  notify({tag='queued',icon=a and '♪' or '▶',title='Download queued',message=(domain(url) or host(url))..' • '..(a and 'Audio' or p),duration=3,buttons={{label='Cancel',fn=function() cancelSlot(j) end}}})
  processQueue(); return true
end
cancelSlot=function(j)
  if not j or jobs[j.key]~=j or j.cancelled then return end; j.cancelled=true; j.stage='cancelling'
  if j.task then signalTask(j,false) else removeJob(j); if j.path or j.attempt>0 then j.stage='cancelled'; j.reason='Cancelled; scratch retained'; failed[j.id]=j else cleanup(j) end end
  processQueue()
end
local function cancelAll()
  local list={}; for _,j in pairs(jobs) do list[#list+1]=j end
  queue={}; postqueue={}; qHead,qTail,pHead,pTail=1,0,1,0
  for _,j in ipairs(list) do cancelSlot(j) end
  notifyQueue={}; if currentNotif then dismissNotification(true) end
  if not stopped then notify({icon='⛔',title='Cancelled',message='Stopping active downloads',duration=3}) end
end
local function escapeHTML(v)
  return tostring(v or ''):gsub('&','&amp;'):gsub('<','&lt;'):gsub('>','&gt;'):gsub('"','&quot;'):gsub("'",'&#39;')
end
local PANEL_HEAD = [[<!doctype html><html><head><meta charset="utf-8"><style>
*{box-sizing:border-box}html,body{margin:0;background:#222326;color:#f5f5f7;font:13px -apple-system,BlinkMacSystemFont,sans-serif}body{padding:16px}h1{font-size:15px;margin:0 0 12px;font-weight:650}button{border:0;border-radius:7px;padding:7px 14px;background:#393a3e;color:#fff;font:inherit;cursor:pointer}button.primary{background:#3478f6}.actions{display:flex;justify-content:flex-end;gap:8px;margin-top:14px}table{width:100%;border-collapse:collapse;font-size:12px}td,th{text-align:left;padding:8px 4px;border-bottom:1px solid #393a3e}th{color:#999;font-weight:500}.muted{color:#a1a1a6;font-size:11px}.ok{color:#78d69a}.warn{color:#f5bd65}.close{float:right;padding:1px 7px;background:transparent;color:#aaa;font-size:17px}.status{margin-top:12px;line-height:1.4}</style></head><body>]]
local dependencyTask, dependencyAction
local function olderVersion(a,b)
  if not a or not b or not a:match('^%d+[%.%d]*$') or not b:match('^%d+[%.%d]*$') then return false end
  local x,y={},{}
  for v in a:gmatch('%d+') do x[#x+1]=tonumber(v) end
  for v in b:gmatch('%d+') do y[#y+1]=tonumber(v) end
  for i=1,math.max(#x,#y) do
    local u,v=x[i] or 0,y[i] or 0
    if u~=v then return u<v end
  end
  return false
end
local function health()
  discoverAll()
  local names={'yt-dlp','ffmpeg','ffprobe','node','deno','brew'}
  local current, latest={}, {}
  local panel, actionError
  local function actionFor(n)
    if not deps[n] then return 'Install' end
    if olderVersion(current[n],latest[n]) then return 'Update' end
  end
  local function render(note)
    local rows={}
    for _,n in ipairs(names) do
      local v=current[n] or (deps[n] and 'Checking...' or 'Missing')
      local l=latest[n] or '—'
      local action=actionFor(n)
      local cls=l==v and 'ok' or (action and 'warn' or '')
      local pkg=n=='ffprobe' and 'ffmpeg' or n
      local control=''
      if action then
        local busy=dependencyAction==pkg
        local label=busy and 'Working…' or action
        control='<button class="primary mini" data-name="'..n..'" '..(maintenance and 'disabled' or '')..'>'..label..'</button>'
      elseif l==v then control='<span class="ok">✓</span>' else control='<span class="muted">—</span>' end
      rows[#rows+1]='<tr><td>'..escapeHTML(n)..'</td><td>'..escapeHTML(v)..'</td><td class="'..cls..'"><div class="latest-cell"><span>'..escapeHTML(l)..'</span><span class="dep-action">'..control..'</span></div></td></tr>'
    end
    return PANEL_HEAD..'<style>.mini{padding:5px 9px;font-size:11px;white-space:nowrap}.mini:disabled{opacity:.5;cursor:default}.latest-cell{display:flex;align-items:center;justify-content:space-between;gap:8px}.dep-action{display:inline-flex;justify-content:center;align-items:center;min-width:62px}.mini{min-width:62px}</style><button class="close" onclick="closePanel()">×</button><h1>Dependencies</h1><table><tr><th>Package</th><th>Current</th><th>Latest</th></tr>'..table.concat(rows)..'</table><div class="status muted">'..escapeHTML(note)..'</div><script>function closePanel(){window.webkit.messageHandlers.autoDlp.postMessage({action:"cancel"})}document.querySelectorAll("button[data-name]").forEach(b=>b.onclick=()=>{document.querySelectorAll("button[data-name]").forEach(x=>x.disabled=true);window.webkit.messageHandlers.autoDlp.postMessage({action:"package",name:b.dataset.name})});document.addEventListener("keydown",e=>{if(e.key==="Escape")closePanel()})</script></body></html>'
  end
  local function refresh(note) if not stopped and dialogWebview==panel then panel:html(render(dependencyAction and ('Working on '..dependencyAction..'…') or actionError or note)) end end
  local function handle(data)
    if data.action=='cancel' then closePopup(); return end
    if data.action~='package' then return end
    local n=data.name
    local allowed={['yt-dlp']=true,ffmpeg=true,ffprobe=true,node=true,deno=true,brew=true}
    if not allowed[n] or not actionFor(n) then return end
    if maintenance or next(active) then refresh('Finish active downloads before changing dependencies.'); return end
    if not deps.brew then
      openPath('https://brew.sh/')
      refresh('Install Homebrew using its official instructions, then reopen this panel.')
      return
    end
    local pkg=n=='ffprobe' and 'ffmpeg' or n
    local args
    if pkg=='brew' then args={'update'}
    elseif not deps[pkg] then args={'install',pkg}
    elseif n=='ffprobe' and not deps.ffprobe then args={'reinstall','ffmpeg'}
    else args={'upgrade',pkg} end
    maintenance=true; dependencyAction=pkg
    refresh('Working…')
    local function done(c,_,e)
      dependencyTask=nil; dependencyAction=nil; maintenance=false; discoverAll()
      if stopped then return end
      if c~=0 then log(e); actionError='Action failed. Check Hammerspoon Console for details.'; refresh(actionError); notify({title='Dependency action failed',message=shorten(redact(e),120)})
      elseif dialogWebview==panel then health()
      else notify({title='Dependency action complete',message=pkg}) end
      processQueue()
    end
    dependencyTask=taskStart(deps.brew,args,done)
    if not dependencyTask then done(-1,'','Could not start Homebrew') end
  end
  panel=openPopup(405,345,render('Checking versions…'),handle)
  if not panel then return end
  -- Keep tasks and timers alive until completion; every request has a deadline.
  local pending=0
  local launching=true
  local failures=0
  local function status()
    if launching or pending>0 then
      if not launching then refresh('Checking versions ('..pending..' remaining)…') end
    elseif failures>0 then
      refresh('Check complete. — = unavailable or not verified.')
    else
      refresh('Check complete. Latest = upstream formula/release version.')
    end
  end
  local function check(path,args,seconds,accept)
    pending=pending+1
    local task,timer,finished
    local function finish(c,o,e)
      if finished then return end
      finished=true
      if timer then timer:stop(); timer=nil end
      task=nil
      local ok,valid=pcall(accept,c,o or '',e or '')
      if not ok or not valid then failures=failures+1 end
      pending=pending-1
      status()
    end
    task=taskStart(path,args,finish)
    if not task then finish(-1,'','Launch failed'); return end
    timer=hs.timer.doAfter(seconds,function()
      local t=task
      finish(-1,'','Timed out')
      if t then pcall(function() t:terminate() end) end
    end)
  end
  for _,n in ipairs(names) do
    if not deps[n] then current[n]='Missing'
    else
      check(deps[n],{(n=='ffmpeg' or n=='ffprobe') and '-version' or '--version'},5,function(c,o)
        local line=o:match('^[^\r\n]+') or ''
        local v=c==0 and line:match('%d+[%d%.]+[%w%.%-]*')
        current[n]=v or (c==0 and 'Unknown' or 'Unavailable')
        return v~=nil
      end)
    end
  end
  -- Query lightweight public formula metadata directly instead of waiting for
  -- brew info --installed, which may enumerate the entire local installation.
  local curl='/usr/bin/curl'
  for _,n in ipairs({'yt-dlp','ffmpeg','node','deno'}) do
    do
      check(curl,{'-fsSL','--connect-timeout','3','--max-time','8','https://formulae.brew.sh/api/formula/'..n..'.json'},10,function(c,o)
        local data=c==0 and decode(o)
        local v=type(data)=='table' and type(data.versions)=='table' and data.versions.stable
        if type(v)~='string' then return false end
        latest[n]=v
        if n=='ffmpeg' then latest.ffprobe=v end
        return true
      end)
    end
  end
  do
    check(curl,{'-fsSL','--connect-timeout','3','--max-time','8','https://api.github.com/repos/Homebrew/brew/releases/latest'},10,function(c,o)
      local data=c==0 and decode(o)
      local v=type(data)=='table' and data.tag_name
      if type(v)~='string' then return false end
      latest.brew=v:gsub('^v',''); return true
    end)
  end
  launching=false; status()
end
local function upgrade()
  if maintenance or next(active) then notify({title='Update unavailable',message='Wait until active jobs finish'}); return end
  if not deps.brew then notify({title='Homebrew missing',message='Update dependencies manually'}); return end
  if hs.dialog.blockAlert('Update dependencies?','Runs brew upgrade for installed download dependencies.','Update','Cancel')~='Update' then return end
  maintenance=true; local args={'upgrade','yt-dlp','ffmpeg'}; if deps.node then args[#args+1]='node' end; if deps.deno then args[#args+1]='deno' end
  local t=taskStart(deps.brew,args,function(c,_,e) maintenance=false; discoverAll(); notify({title=c==0 and 'Update complete' or 'Update failed',message=c==0 and 'Dependencies refreshed' or shorten(redact(e),120)}); processQueue() end)
  if not t then maintenance=false; processQueue() end
end
-- ── Manual URL (bypasses the allow-list, uses a chosen mode) ──
-- A custom webview dialog rather than hs.dialog.textPrompt: the native prompt
-- uses a single-line NSTextField which scrolls to the caret on paste, so long
-- URLs only show their tail. A wrapping <textarea> keeps the whole link visible
-- and gives us room for Video/Audio buttons inside the panel.
local URL_DIALOG_HTML = [[
<!DOCTYPE html>
<html>
<head>
<meta charset="utf-8">
<style>
  :root { color-scheme: dark; }
  * { box-sizing: border-box; }
  html, body { height: 100%; }
  body {
    margin: 0; padding: 14px 16px;
    font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", sans-serif;
    background: #1e1e1e; color: #fff; overflow: hidden;
  }
  h1 { font-size: 14px; font-weight: 600; margin: 0 0 3px; }
  .sub { font-size: 11px; color: #9a9a9a; margin: 0 0 10px; }
  textarea {
    width: 100%; height: 54px; resize: none; display: block;
    white-space: pre-wrap; word-break: break-all; overflow-wrap: anywhere;
    background: #2a2a2a; color: #fff;
    border: 1px solid #3a3a3a; border-radius: 8px;
    padding: 8px 10px; font-size: 12.5px; line-height: 1.35;
    font-family: ui-monospace, SFMono-Regular, Menlo, monospace;
    outline: none;
  }
  textarea:focus { border-color: #3a6df0; }
  textarea::placeholder { color: #666; }
  .err { height: 14px; margin: 4px 2px 0; font-size: 11px; color: #ff6b6b; }
  .actions { display: flex; justify-content: flex-end; gap: 8px; }
  button {
    flex: 1; padding: 8px 12px; border-radius: 8px; font-size: 12.5px;
    border: 1px solid #3a3a3a; background: #2a2a2a; color: #fff;
    cursor: default; outline: none;
  }
  button.primary { background: #3a6df0; border-color: #3a6df0; }
</style>
</head>
<body>
  <h1>Download from URL</h1>
  <p class="sub">Paste a media link.</p>
  <textarea id="url" spellcheck="false" placeholder="https://..."></textarea>
  <div class="err" id="err"></div>
  <div class="actions">
    <button id="cancel">Cancel</button>
    <button id="audio" class="primary">Audio</button>
    <button id="video" class="primary">Video</button>
  </div>
<script>
  var ERR = document.getElementById("err");
  var submitted = false;
  function post(action, selected) {
    if (submitted) return;
    var url = document.getElementById("url").value.trim();
    if (action === "download" && !/^https?:\/\/\S+$/i.test(url)) {
      ERR.textContent = "Please enter a valid http(s) link.";
      return;
    }
    var h = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.autoDlp;
    if (!h) { ERR.textContent = "Hammerspoon bridge unavailable - reload the config."; return; }
    try {
      submitted = true;
      h.postMessage({ action: action, url: url, mode: selected });
    } catch (e) {
      submitted = false;
      ERR.textContent = "postMessage failed: " + (e && e.message ? e.message : e);
    }
  }
  document.getElementById("cancel").onclick = function() { post("cancel"); };
  document.getElementById("audio").onclick = function() { post("download", "audio"); };
  document.getElementById("video").onclick = function() { post("download", "video"); };
  document.getElementById("url").addEventListener("keydown", function(e) {
    if (e.key === "Enter" && !e.shiftKey) { e.preventDefault(); post("download", window.__initialMode || "video"); }
    if (e.key === "Escape") { post("cancel"); }
  });
  window.addEventListener("load", function() {
    var ta = document.getElementById("url");
    ta.focus();
    ta.selectionStart = ta.selectionEnd = ta.value.length;
  });
</script>
</body>
</html>
]]

closePopup=function()
  if popupWatcher then popupWatcher:stop(); popupWatcher=nil end
  local w=dialogWebview; dialogWebview=nil; dialogController=nil
  if w then pcall(function() w:delete() end) end
  if not stopped then hs.timer.doAfter(0.05,showNextNotification) end
end
local function closeURLDialog() closePopup() end
openPopup=function(w,h,html,callback,initialMode)
  closePopup()
  if currentNotif then table.insert(notifyQueue,1,currentNotif); dismissNotification(true) end
  local mb=menubar and menubar:frame()
  local screen=hs.screen.mainScreen()
  if mb then
    for _,sc in ipairs(hs.screen.allScreens()) do local f=sc:fullFrame(); if mb.x>=f.x and mb.x<f.x+f.w and mb.y>=f.y and mb.y<f.y+f.h then screen=sc; break end end
  end
  local sf=screen:frame()
  local x=mb and (mb.x+mb.w/2-w/2) or (sf.x+sf.w-w-8)
  local y=mb and (mb.y+mb.h+6) or (sf.y+6)
  local rect={x=math.max(sf.x+8,math.min(x,sf.x+sf.w-w-8)),y=math.max(sf.y,math.min(y,sf.y+sf.h-h)),w=w,h=h}
  local controller=hs.webview.usercontent.new('autoDlp')
  if initialMode then controller:injectScript({source="window.__initialMode = '"..initialMode.."';",injectionTime='documentStart'}) end
  local view=hs.webview.new(rect,{developerExtrasEnabled=false},controller)
  if not view then return nil end
  controller:setCallback(function(message)
    local data=type(message)=='table' and message.body
    if type(data)~='table' then return end
    hs.timer.doAfter(0,function() if not stopped and dialogWebview==view then callback(data) end end)
  end)
  view:windowStyle(0):allowTextEntry(true):allowNewWindows(false):deleteOnClose(false)
  view:level(hs.canvas.windowLevels.floating)
  pcall(function() view:darkMode(true) end)
  dialogWebview=view; dialogController=controller
  view:html(html):show():bringToFront(true)
  pcall(function() view:hswindow():focus() end)
  popupWatcher=hs.eventtap.new({hs.eventtap.event.types.leftMouseDown,hs.eventtap.event.types.rightMouseDown},function()
    local p=hs.mouse.absolutePosition()
    if p.x<rect.x or p.x>rect.x+w or p.y<rect.y or p.y>rect.y+h then hs.timer.doAfter(0,function() if dialogWebview==view then closePopup() end end) end
    return false
  end)
  popupWatcher:start()
  return view
end
local function downloadFromURL()
  local startMode=mode=='audio' and 'audio' or 'video'
  openPopup(350,166,URL_DIALOG_HTML,function(data)
    if data.action=='cancel' then closePopup(); return end
    if data.action~='download' then return end
    local url=tostring(data.url or ''):match('^%s*(.-)%s*$') or ''
    if not host(url) or url:find('%s') then return end
    closePopup(); enqueue(url,data.mode=='audio',true)
  end,startMode)
end

-- ── Mode switching ──
local function setMode(newMode)
  if mode == newMode then
      updateMenu()
      return
  end

  mode = newMode
  updateMenu()
  notify({
      tag   = "mode",
      icon  = ICONS[newMode],
      title = "Mode: " .. MODE_LABELS[newMode],
      message = MODE_MESSAGES[newMode],
      duration = 2,
  })
end

updateMenu=function()
  local count=0; for _ in pairs(jobs) do count=count+1 end
  if menubar then menubar:setTitle(ICONS[mode]..' '..count) end
  local m={}; local function add(t,f) m[#m+1]={title=t,fn=f,disabled=not f} end
  local list={}; for _,j in pairs(jobs) do list[#list+1]=j end; table.sort(list,function(a,b) return a.id<b.id end)
  for _,j in ipairs(list) do local job=j; m[#m+1]={title=shorten(job.stage..' '..(job.progress or '')..' '..(domain(job.url) or host(job.url) or 'Media')..' #'..job.id,90),menu={{title='Cancel #'..job.id,fn=function() cancelSlot(job) end}}} end
  for id,j in pairs(failed) do local job=j; m[#m+1]={title='Failed #'..id..': '..shorten(job.reason,50),menu={{title='Retry',fn=function() retryJob(job) end},{title='Show scratch folder',fn=function() openPath(job.dir) end},{title='Discard',fn=function() if failed[job.id]==job then failed[job.id]=nil; cleanup(job); updateMenu() end end}}} end
  add('Download URL…',downloadFromURL); m[#m+1]={title='-'}
  for _,v in ipairs(MODES) do local choice=v; add((mode==choice and '✓ ' or '')..MODE_LABELS[choice],function() setMode(choice) end) end
  local profiles={}; for _,v in ipairs({'Fast','Original','Editing'}) do local choice=v; profiles[#profiles+1]={title=(profile==choice and '✓ ' or '')..choice,fn=function() profile=choice; saveState(); updateMenu() end} end
  m[#m+1]={title='Video quality: '..profile,menu=profiles}
  add('Stop All Downloads',cancelAll); add('Open Download Folder',function() openPath(DOWNLOAD_DIR) end); add('Dependency Health Check',health); add('Update Dependencies…',upgrade); lastMenu=m
end
if hs.auto_dlp_unload then pcall(hs.auto_dlp_unload) end
mkdir(DOWNLOAD_DIR); mkdir(WORK_ROOT); mkdir(STATE:match('^(.*)/[^/]+$')); menubar=hs.menubar.new()
cleanupTimer=hs.timer.doEvery(2,function()
  local now=hs.timer.secondsSinceEpoch()
  for _,j in pairs(active) do
    if j.task and j.stopRequested and now-j.stopRequested>5 and not j.forceSent then j.forceSent=true; signalTask(j,true)
    elseif j.task and not j.stopRequested and now-(j.lastActivity or now)>(j.timeout or STALL_SECONDS) then j.stalled=true; signalTask(j,false) end
  end
  processQueue()
end)
function hs.auto_dlp_unload()
  stopped=true; if clipboardWatcher then clipboardWatcher:stop() end; if rightClickWatcher then rightClickWatcher:stop() end; if cleanupTimer then cleanupTimer:stop() end; if completionTimer then completionTimer:stop() end
  closeURLDialog(); stopNotifTimers(); notifyQueue={}; if notifCanvas then pcall(function() notifCanvas:delete() end); notifCanvas=nil end
  for _,j in pairs(active) do j.cancelled=true; if j.task then signalTask(j,false) end end
  if menubar then menubar:delete(); menubar=nil end
end
if not hs._autoDlpShutdownHooked then hs._autoDlpShutdownHooked=true; local prev=hs.shutdownCallback; hs.shutdownCallback=function() if hs.auto_dlp_unload then hs.auto_dlp_unload() end; if prev then prev() end end end
clipboardWatcher=hs.pasteboard.watcher.new(function()
  if mode=='idle' then return end; local text=hs.pasteboard.getContents(); if not text then return end
  for url in text:gmatch("https?://[%w%%%-%._~:/%?#%[%]@!$&%'%(%)%*%+,;=]+") do url=url:gsub('[%.,%?!;]+$',''); if domain(url) then enqueue(url,mode=='audio',false) end end
end)
clipboardWatcher:start()
-- ── Left click = cycle Idle → Video → Audio → Idle ──
local function cycleMode()
  local currentIndex = 1
  for i, m in ipairs(MODES) do
      if m == mode then currentIndex = i; break end
  end
  setMode(MODES[(currentIndex % #MODES) + 1])
end

if menubar then
  -- setClickCallback fires on left click (setMenu is intentionally never
  -- attached, otherwise it would hijack left-click too).
  menubar:setClickCallback(function(_mods)
      cycleMode()
  end)
end

-- ── Right click = pop up the full menu ──
local function isMouseOverMenubar()
  if not menubar then return false end
  local frame = menubar:frame()
  if not frame then return false end
  local loc = hs.mouse.absolutePosition()
  return loc.x >= frame.x and loc.x <= frame.x + frame.w
      and loc.y >= frame.y and loc.y <= frame.y + frame.h
end

rightClickWatcher = hs.eventtap.new(
  { hs.eventtap.event.types.rightMouseUp },
  function(event)
      if isMouseOverMenubar() and menubar then
          updateMenu()   -- refresh live progress lines before showing
          menubar:setMenu(lastMenu)
          menubar:popupMenu(hs.mouse.absolutePosition())
          -- Detach again so a subsequent LEFT click falls through to
          -- setClickCallback's cycle behavior instead of reopening this menu.
          menubar:setMenu(nil)
      end
      return false
  end
)
rightClickWatcher:start()

updateMenu()
notify({
  icon  = ICONS[mode],
  title = "Auto-dlp Ready",
  message = (deps['yt-dlp'] and deps.ffmpeg and deps.ffprobe) and "Left-click to switch modes • Right-click for the menu" or "Missing dependencies: use Dependency Health Check",
  duration = 4,
})