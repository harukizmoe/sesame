--!nonstrict
-- Clipboard history, owned by exactly one writer: this service.
--
-- Text lives in memory unless `persist_history` is on. Images are cached as
-- files in the plugin data directory and deleted when they leave the list or
-- the service stops, so an image never outlives the session.
--
-- The panel publishes `history_delete` requests and `secret_digest` /
-- `secret_clear_at` when it copies a password; it never edits the list.

local model = require("./lib/model.luau")

local IMAGE_LIMIT = 20
local IMAGE_PROBE_MS = 2000

local history = {} -- newest first: { text, ts } or { image = {...}, ts }
local lastText = nil
local lastImageHash = nil
local lastImageProbe = 0
local imageProbeBusy = false
local lastFocusId = nil
local focusBusy = false
local lastFocusPoll = 0
local limit = 200
local persist = false
local dataPath = nil
local imageDir = nil

local function drop_entry(index)
  local entry = table.remove(history, index)
  if entry ~= nil and entry.image ~= nil then
    noctalia.removeFile(entry.image.path)
  end
end

local function trim_to_limit()
  while #history > limit do
    local victim
    for i = #history, 1, -1 do
      if history[i].pinned ~= true then
        victim = i
        break
      end
    end
    if victim == nil then
      break
    end
    drop_entry(victim)
  end
  local images = 0
  for i = 1, #history do
    if history[i].image ~= nil then
      images = images + 1
    end
  end
  for i = #history, 1, -1 do
    if images <= IMAGE_LIMIT then
      break
    end
    if history[i].image ~= nil and history[i].pinned ~= true then
      drop_entry(i)
      images = images - 1
    end
  end
end

local function save()
  if not persist or not dataPath then
    return
  end
  local plain = {}
  for _, entry in ipairs(history) do
    if entry.text ~= nil then
      local row = { text = entry.text, ts = entry.ts }
      if entry.pinned == true then
        row.pinned = true
      end
      plain[#plain + 1] = row
    end
  end
  local encoded = noctalia.json.encode(plain)
  if not encoded then
    noctalia.log("sesame: could not encode history")
    return
  end
  local ok, err = noctalia.writeFile(dataPath, encoded)
  if not ok then
    noctalia.log("sesame: could not save history: " .. tostring(err))
  end
end

local function publish()
  local copy = {}
  for i, entry in ipairs(history) do
    if entry.image ~= nil then
      copy[i] = {
        ts = entry.ts,
        image = {
          hash = entry.image.hash,
          path = entry.image.path,
          size = entry.image.size,
          ext = entry.image.ext,
          width = entry.image.width,
          height = entry.image.height,
        },
      }
    else
      copy[i] = { text = entry.text, ts = entry.ts }
    end
    if entry.pinned == true then
      copy[i].pinned = true
    end
  end
  noctalia.state.set("history", copy)
end

local function load_file()
  history = {}
  if not persist or not dataPath then
    return
  end
  local raw = noctalia.readFile(dataPath)
  if not raw then
    return
  end
  local decoded = noctalia.json.decode(raw)
  if type(decoded) ~= "table" then
    return
  end
  for _, entry in ipairs(decoded) do
    if type(entry) == "table"
      and type(entry.text) == "string"
      and entry.text ~= ""
      and #entry.text <= model.MAX_TEXT_BYTES
      and type(entry.ts) == "number"
    then
      history[#history + 1] = {
        text = entry.text,
        ts = entry.ts,
        pinned = entry.pinned == true or nil,
      }
    end
  end
  trim_to_limit()
end

local function clean_image_dir()
  local dir = noctalia.pluginDataDir()
  if not dir then
    return
  end
  imageDir = dir .. "/images"
  noctalia.mkdirAll(imageDir)
  local files = noctalia.listDir(imageDir)
  if files then
    for _, name in ipairs(files) do
      noctalia.removeFile(imageDir .. "/" .. name)
    end
  end
end

local function apply_config()
  limit = math.floor(tonumber(noctalia.getConfig("history_limit")) or 200)
  if limit < 1 then
    limit = 1
  end
  local wantPersist = noctalia.getConfig("persist_history") == true
  local dir = noctalia.pluginDataDir()
  dataPath = dir and (dir .. "/history.json") or nil

  if wantPersist and not persist then
    persist = true
    load_file()
    save()
  elseif persist and not wantPersist then
    persist = false
    if dataPath and noctalia.fileExists(dataPath) then
      noctalia.removeFile(dataPath)
    end
  end
  trim_to_limit()
  save()
end

local function suppressed(text)
  local digest = noctalia.state.get("secret_digest")
  if type(digest) ~= "number" then
    return false
  end
  -- Stays in force until the user copies a different password. If the clear
  -- below ever fails, the secret still cannot fall into the history.
  return model.hash(text) == digest
end

local function push(text, now)
  if type(text) ~= "string" or text == "" or #text > model.MAX_TEXT_BYTES then
    return
  end
  if text:match("^%s*$") then
    return
  end
  if text == lastText then
    return
  end
  lastText = text
  lastImageHash = nil
  if suppressed(text) then
    return
  end
  local pinned = false
  for i, entry in ipairs(history) do
    if entry.text == text then
      pinned = entry.pinned == true
      drop_entry(i)
      break
    end
  end
  table.insert(history, 1, { text = text, ts = now, pinned = pinned or nil })
  trim_to_limit()
  publish()
  save()
end

local function push_image(image, now)
  if lastImageHash == image.hash then
    return
  end
  lastImageHash = image.hash
  lastText = nil
  local pinned = false
  for i, entry in ipairs(history) do
    if entry.image ~= nil and entry.image.hash == image.hash then
      pinned = entry.pinned == true
      drop_entry(i)
      break
    end
  end
  table.insert(history, 1, { image = image, ts = now, pinned = pinned or nil })
  trim_to_limit()
  publish()
  save()
end

local function image_type(types)
  local available = {}
  for line in (types or ""):gmatch("[^\r\n]+") do
    available[line:gsub("%s+", "")] = true
  end
  for _, mime in ipairs({ "image/png", "image/jpeg", "image/webp" }) do
    if available[mime] then
      return mime
    end
  end
  return nil
end

local function ext_for(mime)
  if mime == "image/png" then
    return "png"
  elseif mime == "image/jpeg" then
    return "jpg"
  elseif mime == "image/webp" then
    return "webp"
  end
  return nil
end

local function probe_image(now)
  if imageDir == nil or imageProbeBusy or now - lastImageProbe < IMAGE_PROBE_MS then
    return
  end
  imageProbeBusy = true
  lastImageProbe = now
  local accepted = noctalia.runAsync({ "wl-paste", "--list-types" }, function(types)
    if types == nil or types.exitCode ~= 0 then
      imageProbeBusy = false
      return
    end
    local mime = image_type(types.stdout)
    local ext = mime and ext_for(mime)
    if ext == nil then
      imageProbeBusy = false
      return
    end
    local incoming = imageDir .. "/incoming-" .. tostring(now) .. "." .. ext
    local script = 'wl-paste --type "$2" > "$1" && sha256sum "$1" && file --brief "$1"'
    local started = noctalia.runAsync({ "sh", "-c", script, "sh", incoming, mime }, function(result)
      imageProbeBusy = false
      if result == nil or result.exitCode ~= 0 then
        noctalia.removeFile(incoming)
        return
      end
      local hash = (result.stdout or ""):match("^(%x+)")
      if hash == nil then
        noctalia.removeFile(incoming)
        return
      end
      local final = imageDir .. "/" .. hash .. "." .. ext
      if noctalia.fileExists(final) then
        noctalia.removeFile(incoming)
      elseif not noctalia.renameFile(incoming, final) then
        noctalia.removeFile(incoming)
        return
      end
      local info = noctalia.fileInfo(final)
      local width, height = (result.stdout or ""):match("(%d+)%s*[xX]%s*(%d+)")
      push_image({
        hash = hash,
        path = final,
        ext = ext,
        size = info and info.size or 0,
        width = tonumber(width) or 0,
        height = tonumber(height) or 0,
      }, now)
    end)
    if not started then
      imageProbeBusy = false
    end
  end)
  if not accepted then
    imageProbeBusy = false
  end
end

-- Copying a password schedules this. If the clipboard still holds it, empty
-- the clipboard rather than leave the secret behind.
local function clear_secret(now)
  local clearAt = noctalia.state.get("secret_clear_at")
  if type(clearAt) ~= "number" or clearAt == 0 or now < clearAt then
    return
  end
  local digest = noctalia.state.get("secret_digest")
  local current = noctalia.clipboardText()
  if digest ~= nil and current ~= nil and model.hash(current) == digest then
    noctalia.copyToClipboard("", "text/plain")
    -- The host API accepts an empty string and reports success, but the
    -- selection can keep the old text. wl-copy with an empty argument clears.
    noctalia.runAsync({ "wl-copy", "" }, function(result)
      if result == nil or result.exitCode ~= 0 then
        noctalia.notifyError(noctalia.tr("notify.clear_failed"), noctalia.tr("notify.clear_failed_body"))
      end
    end)
    lastText = nil
  end
  noctalia.state.set("secret_clear_at", 0)
end

noctalia.state.watch("history_delete", function(request)
  if type(request) ~= "table" then
    return
  end
  for i, entry in ipairs(history) do
    local same_text = request.text ~= nil and entry.text == request.text
    local same_image = request.image_hash ~= nil
      and entry.image ~= nil
      and entry.image.hash == request.image_hash
    if same_text or same_image then
      drop_entry(i)
      break
    end
  end
  noctalia.state.set("history_delete", nil)
  publish()
  save()
end)

noctalia.state.watch("history_pin", function(request)
  if type(request) ~= "table" then
    return
  end
  for _, entry in ipairs(history) do
    local same_text = request.text ~= nil and entry.text == request.text
    local same_image = request.image_hash ~= nil
      and entry.image ~= nil
      and entry.image.hash == request.image_hash
    if same_text or same_image then
      if entry.pinned == true then
        entry.pinned = nil
      else
        entry.pinned = true
      end
      break
    end
  end
  noctalia.state.set("history_pin", nil)
  publish()
  save()
end)

function onConfigChanged()
  apply_config()
  publish()
end

function onExit(_signal, reason)
  if reason ~= "reload" then
    for _, entry in ipairs(history) do
      if entry.image ~= nil then
        noctalia.removeFile(entry.image.path)
      end
    end
    history = {}
  end
end

clean_image_dir()
apply_config()
noctalia.setUpdateInterval(1000)

local seed = noctalia.clipboardText()
if seed then
  push(seed, noctalia.nowMs())
end
publish()

function update()
  local now = noctalia.nowMs()
  clear_secret(now)
  if not focusBusy and now - lastFocusPoll >= 1000 then
    focusBusy = true
    lastFocusPoll = now
    noctalia.runAsync({ "niri", "msg", "--json", "focused-window" }, function(result)
      focusBusy = false
      if result == nil or result.exitCode ~= 0 then
        return
      end
      local id = (result.stdout or ""):match('"id"%s*:%s*(%d+)')
      if id ~= nil and id ~= lastFocusId then
        lastFocusId = id
        noctalia.state.set("focus_window", tonumber(id))
      end
    end)
  end
  local text = noctalia.clipboardText()
  if text ~= nil and text ~= "" then
    push(text, now)
  else
    probe_image(now)
  end
end
