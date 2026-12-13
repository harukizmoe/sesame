local scenario = arg[1] or "both"
local DIR = os.tmpname()
os.remove(DIR)
os.execute("mkdir -p '" .. DIR .. "'")
local BIN = DIR .. "/bin"
os.execute("mkdir -p '" .. BIN .. "'")

local function quote(value)
  return "'" .. tostring(value):gsub("'", "'\\''") .. "'"
end

local function read_file(path)
  local handle = io.open(path, "rb")
  if not handle then return nil end
  local text = handle:read("*a")
  handle:close()
  return text
end

local function write_file(path, content)
  local handle = io.open(path, "wb")
  if not handle then return false end
  handle:write(content)
  handle:close()
  return true
end

local function exists(path)
  local handle = io.open(path, "rb")
  if handle then handle:close() return true end
  return false
end

local function list_dir(dir)
  local handle = io.popen("ls -1 " .. quote(dir) .. " 2>/dev/null")
  local out = handle:read("*a")
  handle:close()
  local names = {}
  for line in out:gmatch("[^\n]+") do names[#names + 1] = line end
  return names
end

local function encode(value)
  local kind = type(value)
  if kind == "nil" then return "null" end
  if kind == "boolean" or kind == "number" then return tostring(value) end
  if kind == "string" then
    return '"' .. value:gsub("\\", "\\\\"):gsub('"', '\\"'):gsub("\n", "\\n"):gsub("\r", "\\r"):gsub("\t", "\\t") .. '"'
  end
  if kind == "table" then
    if #value > 0 or next(value) == nil then
      local out = {}
      for i, item in ipairs(value) do out[i] = encode(item) end
      return "[" .. table.concat(out, ",") .. "]"
    end
    local out = {}
    for key, item in pairs(value) do out[#out + 1] = encode(tostring(key)) .. ":" .. encode(item) end
    return "{" .. table.concat(out, ",") .. "}"
  end
  error("unsupported json type " .. kind)
end

local function decode(text)
  local i = 1
  local function ws()
    while text:sub(i, i):match("%s") do i = i + 1 end
  end
  local function value()
    ws()
    local char = text:sub(i, i)
    if char == '"' then
      i = i + 1
      local out = {}
      while true do
        local ch = text:sub(i, i)
        if ch == '"' then i = i + 1 break end
        if ch == "\\" then
          local next_char = text:sub(i + 1, i + 1)
          i = i + 2
          if next_char == "n" then out[#out + 1] = "\n"
          elseif next_char == "t" then out[#out + 1] = "\t"
          elseif next_char == "r" then out[#out + 1] = "\r"
          else out[#out + 1] = next_char end
        else
          out[#out + 1] = ch
          i = i + 1
        end
      end
      return table.concat(out)
    elseif char == "[" then
      i = i + 1
      local out = {}
      ws()
      if text:sub(i, i) == "]" then i = i + 1 return out end
      while true do
        out[#out + 1] = value()
        ws()
        local sep = text:sub(i, i)
        i = i + 1
        if sep == "]" then break end
      end
      return out
    elseif char == "{" then
      i = i + 1
      local out = {}
      ws()
      if text:sub(i, i) == "}" then i = i + 1 return out end
      while true do
        local key = value()
        ws()
        i = i + 1
        out[key] = value()
        ws()
        local sep = text:sub(i, i)
        i = i + 1
        if sep == "}" then break end
      end
      return out
    elseif text:sub(i, i + 3) == "true" then
      i = i + 4
      return true
    elseif text:sub(i, i + 4) == "false" then
      i = i + 5
      return false
    elseif text:sub(i, i + 3) == "null" then
      i = i + 4
      return nil
    end
    local number = text:match("^-?%d+%.?%d*[eE]?[-+]?%d*", i)
    i = i + #number
    return tonumber(number)
  end
  return value()
end

local KEY = "test-key-0123456789abcdef"
write_file(BIN .. "/gopass", [[
#!/bin/sh
if [ "$1" = "show" ] && [ "$2" = "-o" ]; then printf '%s\n' 'test-key-0123456789abcdef'; exit 0; fi
if [ "$1" = "generate" ]; then exit 0; fi
if [ "$1" = "ls" ]; then exit 0; fi
if [ "$1" = "show" ]; then printf 'oldpass\n---\nusername: alice\n'; exit 0; fi
exit 0
]])
os.execute("chmod +x " .. quote(BIN .. "/gopass"))

local config = { history_limit = 200, persist_history = true, copy_clear_seconds = 45, default_action = "copy" }
if scenario == "nil" then config.persist_history = nil end
if scenario == "false" then config.persist_history = false end

local state = {}
local watchers = {}
local unreadable_plain = scenario == "plain_unreadable"

local function run_async(argv, callback)
  local parts = {}
  for _, arg in ipairs(argv) do parts[#parts + 1] = quote(arg) end
  local err = DIR .. "/.stderr"
  local cmd = "PATH=" .. quote(BIN .. ":" .. (os.getenv("PATH") or "")) .. " "
    .. table.concat(parts, " ") .. " 2>" .. quote(err) .. "; printf '\\n__RC__%d' \"$?\""
  local handle = io.popen(cmd, "r")
  local out = handle:read("*a")
  handle:close()
  local body, rc = out:match("^(.-)\n__RC__(%d+)$")
  if body == nil then body, rc = out, "1" end
  local stderr = read_file(err) or ""
  os.remove(err)
  callback({ exitCode = tonumber(rc), stdout = body, stderr = stderr, timedOut = false, stdoutTruncated = false })
  return true
end

noctalia = {
  pluginDataDir = function() return DIR end,
  getConfig = function(key) return config[key] end,
  mkdirAll = function(path) os.execute("mkdir -p " .. quote(path)) return true end,
  listDir = function(path) return list_dir(path) end,
  removeFile = function(path) os.remove(path) return true end,
  readFile = function(path)
    if unreadable_plain and path == DIR .. "/history.json" then return nil end
    return read_file(path)
  end,
  writeFile = function(path, content) return write_file(path, content) end,
  fileExists = function(path) return exists(path) end,
  renameFile = function(from, to) return os.rename(from, to) end,
  fileInfo = function(path)
    local handle = io.open(path, "rb")
    if not handle then return nil end
    local size = handle:seek("end")
    handle:close()
    return { size = size, mtime = 0, isDir = false }
  end,
  json = { encode = encode, decode = decode },
  state = {
    get = function(key) return state[key] end,
    set = function(key, value)
      state[key] = value
      for _, fn in ipairs(watchers[key] or {}) do fn(value) end
    end,
    watch = function(key, fn)
      watchers[key] = watchers[key] or {}
      watchers[key][#watchers[key] + 1] = fn
    end,
  },
  runAsync = run_async,
  clipboardText = function() return nil end,
  copyToClipboard = function() return true end,
  nowMs = function() return os.time() * 1000 end,
  setUpdateInterval = function() end,
  log = function(message) if os.getenv("VERBOSE") then print("log: " .. tostring(message)) end end,
  notify = function() end,
  notifyError = function() end,
  tr = function(key) return key end,
}

if scenario == "both" or scenario == "nil" then
  local enc_json = '[{"text":"enc-row","ts":2}]'
  write_file(DIR .. "/enc.json", enc_json)
  os.execute("printf '%s\\n' " .. quote(KEY) .. " | openssl enc -aes-256-cbc -pbkdf2 -md sha256 -salt -pass stdin -in "
    .. quote(DIR .. "/enc.json") .. " -out " .. quote(DIR .. "/enc.bin"))
  os.execute("base64 -w0 " .. quote(DIR .. "/enc.bin") .. " > " .. quote(DIR .. "/history.enc"))
  os.remove(DIR .. "/enc.json")
  os.remove(DIR .. "/enc.bin")
end
if scenario == "both" or scenario == "plain_unreadable" then
  write_file(DIR .. "/history.json", '[{"text":"plain-row","ts":1}]')
end
if scenario == "false" then
  write_file(DIR .. "/history.json", "[]")
  write_file(DIR .. "/history.enc", "enc")
end

package.preload["./lib/model.luau"] = function() return dofile("lib/model.luau") end
package.preload["./model.luau"] = function() return dofile("lib/model.luau") end
package.preload["./lib/history.luau"] = function() return dofile("lib/history.luau") end
package.preload["./lib/run.luau"] = function() return dofile("lib/run.luau") end
package.preload["./lib/temp.luau"] = function() return dofile("lib/temp.luau") end

local failures = 0
local checks = 0
local function check(name, condition, detail)
  checks = checks + 1
  if not condition then
    failures = failures + 1
    io.write("FAIL ", name, detail and (" " .. detail) or "", "\n")
  end
end

local ok, err = pcall(dofile, "service.luau")
check("service loads", ok, tostring(err))
if not ok then
  os.execute("rm -rf " .. quote(DIR))
  io.write("1 failure\n")
  os.exit(1)
end

local published = state.history or {}
local texts = {}
for _, entry in ipairs(published) do texts[#texts + 1] = entry.text or "image" end

if scenario == "both" then
  check("plain row loaded", table.concat(texts, ","):find("plain-row", 1, true) ~= nil, table.concat(texts, ","))
  check("encrypted row loaded", table.concat(texts, ","):find("enc-row", 1, true) ~= nil, table.concat(texts, ","))
  check("plaintext removed after merge", not exists(DIR .. "/history.json"))
  check("encrypted history exists", exists(DIR .. "/history.enc"))
  local function pinned_of(text)
    for _, entry in ipairs(state.history or {}) do
      if entry.text == text then return entry.pinned end
    end
  end
  noctalia.state.set("history_pin", { text = "plain-row", pinned = true })
  check("pin sets true", pinned_of("plain-row") == true)
  noctalia.state.set("history_pin", { text = "plain-row", pinned = true })
  check("duplicate pin keeps true", pinned_of("plain-row") == true)
  noctalia.state.set("history_pin", { text = "plain-row", pinned = false })
  check("pin sets false", pinned_of("plain-row") == nil)
elseif scenario == "nil" then
  check("nil config keeps encrypted history", exists(DIR .. "/history.enc"))
  check("nil config loads encrypted row", table.concat(texts, ","):find("enc-row", 1, true) ~= nil, table.concat(texts, ","))
elseif scenario == "plain_unreadable" then
  check("unreadable plaintext kept", exists(DIR .. "/history.json"))
  check("unreadable plaintext reports error", tostring(state.history_error):find("could not read history.json", 1, true) ~= nil, tostring(state.history_error))
elseif scenario == "false" then
  check("false deletes encrypted history", not exists(DIR .. "/history.enc"))
  check("false deletes plaintext history", not exists(DIR .. "/history.json"))
end

if scenario == "exit" then
  write_file(DIR .. "/history.tmp", "tmp")
  write_file(DIR .. "/history.dec", "dec")
  write_file(DIR .. "/history.enc.bin", "bin")
  write_file(DIR .. "/history.enc.tmp", "enctmp")
  onExit("shutdown")
  check("exit removes tmp", not exists(DIR .. "/history.tmp"))
  check("exit removes dec", not exists(DIR .. "/history.dec"))
  check("exit removes enc bin", not exists(DIR .. "/history.enc.bin"))
  check("exit removes enc tmp", not exists(DIR .. "/history.enc.tmp"))
end

for _, name in ipairs({ "history.tmp", "history.dec", "history.enc.bin", "history.enc.tmp" }) do
  check("no leftover " .. name, not exists(DIR .. "/" .. name))
end

os.execute("rm -rf " .. quote(DIR))
if failures > 0 then
  io.write(failures, " failures\n")
  os.exit(1)
end
io.write(scenario, ": ", checks, " checks, 0 failures\n")
