--!nonstrict
-- Clipboard history, owned by exactly one writer: this service.
--
-- The panel publishes `history_delete` requests and `secret_digest` /
-- `secret_clear_at` when it copies a password; it never edits the list. State
-- values are plain tables copied between entries by the host.

local model = require("./lib/model.luau")

local history = {} -- newest first: { text = string, ts = number }
local lastText = nil
local limit = 200
local persist = false
local dataPath = nil

local function trim_to_limit()
  while #history > limit do
    table.remove(history)
  end
end

local function save()
  if not persist or not dataPath then
    return
  end
  local encoded = noctalia.json.encode(history)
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
    copy[i] = { text = entry.text, ts = entry.ts }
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
      history[#history + 1] = { text = entry.text, ts = entry.ts }
    end
  end
  trim_to_limit()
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
  if suppressed(text) then
    return
  end
  for i, entry in ipairs(history) do
    if entry.text == text then
      table.remove(history, i)
      break
    end
  end
  table.insert(history, 1, { text = text, ts = now })
  trim_to_limit()
  publish()
  save()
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
    if entry.ts == request.ts and entry.text == request.text then
      table.remove(history, i)
      break
    end
  end
  noctalia.state.set("history_delete", nil)
  publish()
  save()
end)

function onConfigChanged()
  apply_config()
  publish()
end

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
  push(noctalia.clipboardText(), now)
end
