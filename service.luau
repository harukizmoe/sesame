--!nonstrict
-- Clipboard history, owned by exactly one writer: this service.
-- Text stays in memory unless `persist_history` is on. Images are cached files
-- that are deleted when they leave the list or the service stops.
-- The panel publishes delete, pin, and secret-digest requests; it never edits
-- the list itself.

local model = require("./lib/model.luau")

local IMAGE_LIMIT = 20
local IMAGE_PROBE_MS = 2000
local IMAGE_MIMES = { "image/png", "image/jpeg", "image/webp" }
local IMAGE_EXT = { ["image/png"] = "png", ["image/jpeg"] = "jpg", ["image/webp"] = "webp" }

local history = {}
local last_text, last_image_hash = nil, nil
local last_image_probe, image_probe_busy = 0, false
local last_focus_id, focus_busy, last_focus_poll = nil, false, 0
local limit, persist, data_path, image_dir = 200, false, nil, nil

local function run(argv, done)
  local function finish(result)
    if done then done(result, result ~= nil and result.exitCode == 0) end
  end
  if not noctalia.runAsync(argv, finish) then finish(nil) end
end

local function drop_entry(index)
  local entry = table.remove(history, index)
  if entry ~= nil and entry.image ~= nil then noctalia.removeFile(entry.image.path) end
end

local function drop_last(predicate)
  for i = #history, 1, -1 do
    if predicate(history[i]) then
      drop_entry(i)
      return true
    end
  end
  return false
end

local function trim_to_limit()
  while #history > limit and drop_last(function(entry) return entry.pinned ~= true end) do end
  local images = 0
  for _, entry in ipairs(history) do
    if entry.image ~= nil then images = images + 1 end
  end
  while images > IMAGE_LIMIT and drop_last(function(entry) return entry.image ~= nil and entry.pinned ~= true end) do
    images = images - 1
  end
end

local function save()
  if not persist or not data_path then return end
  local rows = {}
  for _, entry in ipairs(history) do
    if entry.text ~= nil then
      rows[#rows + 1] = { text = entry.text, ts = entry.ts, pinned = entry.pinned == true or nil }
    end
  end
  local encoded = noctalia.json.encode(rows)
  if not encoded then
    noctalia.log("sesame: could not encode history")
    return
  end
  local ok, err = noctalia.writeFile(data_path, encoded)
  if not ok then noctalia.log("sesame: could not save history: " .. tostring(err)) end
end

local function publish()
  local copy = {}
  for i, entry in ipairs(history) do
    if entry.image ~= nil then
      local image = entry.image
      copy[i] = {
        ts = entry.ts,
        image = { hash = image.hash, path = image.path, size = image.size, ext = image.ext, width = image.width, height = image.height },
      }
    else
      copy[i] = { text = entry.text, ts = entry.ts }
    end
    if entry.pinned == true then copy[i].pinned = true end
  end
  noctalia.state.set("history", copy)
end

local function load_file()
  if not persist or not data_path then return end
  local raw = noctalia.readFile(data_path)
  if not raw then return end
  local decoded = noctalia.json.decode(raw)
  if type(decoded) ~= "table" then return end
  local seen = {}
  for _, entry in ipairs(history) do
    if entry.text ~= nil then seen[entry.text] = true end
  end
  for _, entry in ipairs(decoded) do
    if type(entry) == "table" and type(entry.text) == "string" and entry.text ~= ""
      and #entry.text <= model.MAX_TEXT_BYTES and type(entry.ts) == "number"
      and not seen[entry.text] then
      history[#history + 1] = { text = entry.text, ts = entry.ts, pinned = entry.pinned == true or nil }
      seen[entry.text] = true
    end
  end
  trim_to_limit()
end

local function clean_image_dir()
  local dir = noctalia.pluginDataDir()
  if not dir then return end
  image_dir = dir .. "/images"
  noctalia.mkdirAll(image_dir)
  for _, name in ipairs(noctalia.listDir(image_dir) or {}) do
    noctalia.removeFile(image_dir .. "/" .. name)
  end
end

local function apply_config()
  limit = math.max(1, math.floor(tonumber(noctalia.getConfig("history_limit")) or 200))
  local want_persist = noctalia.getConfig("persist_history") == true
  local dir = noctalia.pluginDataDir()
  data_path = dir and (dir .. "/history.json") or nil
  if want_persist and not persist then
    persist = true
    load_file()
    save()
  elseif persist and not want_persist then
    persist = false
    if data_path and noctalia.fileExists(data_path) then noctalia.removeFile(data_path) end
  end
  trim_to_limit()
  save()
end

local function suppressed(text)
  local digest = noctalia.state.get("secret_digest")
  -- Stays in force until the user copies a different password. If the clear
  -- fails, the secret still cannot fall into the history.
  return type(digest) == "number" and model.hash(text) == digest
end

local function index_of_text(text)
  for i, entry in ipairs(history) do
    if entry.text == text then return i end
  end
end

local function index_of_image(hash)
  for i, entry in ipairs(history) do
    if entry.image ~= nil and entry.image.hash == hash then return i end
  end
end

local function push(text, now)
  if type(text) ~= "string" or text == "" or #text > model.MAX_TEXT_BYTES or text:match("^%s*$") then return end
  if text == last_text then return end
  last_text, last_image_hash = text, nil
  if suppressed(text) then return end
  local index = index_of_text(text)
  local pinned = false
  if index ~= nil then
    pinned = history[index].pinned == true
    drop_entry(index)
  end
  table.insert(history, 1, { text = text, ts = now, pinned = pinned or nil })
  trim_to_limit()
  publish()
  save()
end

local function push_image(image, now)
  if last_image_hash == image.hash then return end
  last_image_hash, last_text = image.hash, nil
  local index = index_of_image(image.hash)
  local pinned = false
  if index ~= nil then
    pinned = history[index].pinned == true
    drop_entry(index)
  end
  table.insert(history, 1, { image = image, ts = now, pinned = pinned or nil })
  trim_to_limit()
  publish()
  save()
end

local function image_type(types)
  local available = {}
  for line in (types or ""):gmatch("[^\r\n]+") do available[line:gsub("%s+", "")] = true end
  for _, mime in ipairs(IMAGE_MIMES) do
    if available[mime] then return mime end
  end
end

local function probe_image(now)
  if image_dir == nil or image_probe_busy or now - last_image_probe < IMAGE_PROBE_MS then return end
  image_probe_busy = true
  last_image_probe = now
  run({ "wl-paste", "--list-types" }, function(types, ok)
    if not ok then
      image_probe_busy = false
      return
    end
    local mime = image_type(types.stdout)
    local ext = mime and IMAGE_EXT[mime]
    if ext == nil then
      image_probe_busy = false
      return
    end
    local incoming = image_dir .. "/incoming-" .. tostring(now) .. "." .. ext
    local script = 'wl-paste --type "$2" > "$1" && sha256sum "$1" && file --brief "$1"'
    run({ "sh", "-c", script, "sh", incoming, mime }, function(result, copied)
      image_probe_busy = false
      if not copied then
        noctalia.removeFile(incoming)
        return
      end
      local hash = (result.stdout or ""):match("^(%x+)")
      if hash == nil then
        noctalia.removeFile(incoming)
        return
      end
      local final = image_dir .. "/" .. hash .. "." .. ext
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
  end)
end

-- Copying a password schedules this. If the clipboard still holds it, empty
-- the clipboard rather than leave the secret behind.
local function clear_secret(now)
  local clear_at = noctalia.state.get("secret_clear_at")
  if type(clear_at) ~= "number" or clear_at == 0 or now < clear_at then return end
  local digest = noctalia.state.get("secret_digest")
  local current = noctalia.clipboardText()
  if digest ~= nil and current ~= nil and model.hash(current) == digest then
    noctalia.copyToClipboard("", "text/plain")
    -- The host accepts an empty string but the selection can keep the old
    -- text; wl-copy with an empty argument clears it.
    run({ "wl-copy", "" }, function(_, ok)
      if not ok then noctalia.notifyError(noctalia.tr("notify.clear_failed"), noctalia.tr("notify.clear_failed_body")) end
    end)
    last_text = nil
  end
  noctalia.state.set("secret_clear_at", 0)
end

local function request_matches(entry, request)
  return (request.text ~= nil and entry.text == request.text)
    or (request.image_hash ~= nil and entry.image ~= nil and entry.image.hash == request.image_hash)
end

local function request_index(request)
  for i, entry in ipairs(history) do
    if request_matches(entry, request) then return i end
  end
end

noctalia.state.watch("history_delete", function(request)
  if type(request) ~= "table" then return end
  local index = request_index(request)
  if index ~= nil then drop_entry(index) end
  noctalia.state.set("history_delete", nil)
  publish()
  save()
end)

noctalia.state.watch("history_pin", function(request)
  if type(request) ~= "table" then return end
  local index = request_index(request)
  if index ~= nil then
    if history[index].pinned == true then
      history[index].pinned = nil
    else
      history[index].pinned = true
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
      if entry.image ~= nil then noctalia.removeFile(entry.image.path) end
    end
    history = {}
  end
end

clean_image_dir()
apply_config()
noctalia.setUpdateInterval(1000)

local seed = noctalia.clipboardText()
if seed then push(seed, noctalia.nowMs()) end
publish()

function update()
  local now = noctalia.nowMs()
  clear_secret(now)
  if not focus_busy and now - last_focus_poll >= 1000 then
    focus_busy = true
    last_focus_poll = now
    run({ "niri", "msg", "--json", "focused-window" }, function(result, ok)
      focus_busy = false
      if not ok then return end
      local id = (result.stdout or ""):match('"id"%s*:%s*(%d+)')
      if id ~= nil and id ~= last_focus_id then
        last_focus_id = id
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
