--!nonstrict
-- Pure item model: clipboard text, clipboard images, and gopass names share
-- one row type with a `kind` discriminator. Nothing here touches the host
-- beyond the scorer passed to `filter`, so the module also runs under plain
-- Lua 5.4 for the unit test.

local M = {}

local PREVIEW_CHARS = 120
local MAX_TEXT_BYTES = 65536
M.MAX_TEXT_BYTES = MAX_TEXT_BYTES

local function trim(text)
  return (text:gsub("^%s+", ""):gsub("%s+$", ""))
end

function M.hash(text)
  local h = 5381
  for i = 1, #text do
    h = (h * 33 + string.byte(text, i)) % 4294967296
  end
  return h
end

-- One line of visible text, cut on a UTF-8 boundary.
function M.preview(text, maxChars)
  if type(text) ~= "string" then
    return ""
  end
  local line = text:gsub("[%z\1-\31\127]+", " ")
  line = trim((line:gsub("%s+", " ")))
  local limit = maxChars or PREVIEW_CHARS
  if #line <= limit then
    return line
  end
  if utf8 and utf8.offset then
    local boundary = utf8.offset(line, limit + 1)
    if boundary then
      return line:sub(1, boundary - 1) .. "..."
    end
  end
  return line:sub(1, limit) .. "..."
end

-- `gopass ls --flat`, one name per line.
function M.parse_list(stdout)
  local names = {}
  if type(stdout) ~= "string" then
    return names
  end
  for line in stdout:gmatch("[^\r\n]+") do
    local name = trim(line)
    if name ~= "" and name:sub(1, 1) ~= "#" then
      names[#names + 1] = name
    end
  end
  return names
end

local function unquote(value)
  value = trim(value)
  if #value >= 2 then
    local first = value:sub(1, 1)
    if (first == '"' or first == "'") and value:sub(-1) == first then
      value = value:sub(2, -2)
      if first == '"' then
        value = value:gsub('\\"', '"'):gsub("\\\\", "\\")
      end
    end
  end
  return value
end

local function yaml_scalar(value)
  local text = tostring(value or "")
  local needs_quote = text == ""
    or text:find('[%s:#%[%]%{%},&%*!|>"\']') ~= nil
    or text:find("[\128-\255]") ~= nil
  if needs_quote then
    return '"' .. text:gsub("\\", "\\\\"):gsub('"', '\\"') .. '"'
  end
  return text
end

-- gopass entry: first line is the password; an optional `---` line starts a
-- YAML body of single-line `key: value` fields. Returns
-- { password = string, fields = { { key, value }... }, plain = bool }.
function M.parse_entry(stdout)
  local text = type(stdout) == "string" and stdout or ""
  text = text:gsub("\r\n", "\n")

  local password
  local body = ""
  local plain = false
  if text:match("^%-%-%-\n") then
    password = ""
    body = text:sub(5)
  else
    local sep_start = text:find("\n%-%-%-\n", 1, false)
    local sep_tail = text:find("\n%-%-%-$", 1, false)
    if sep_start then
      password = text:sub(1, sep_start - 1)
      body = text:sub(sep_start + 5)
    elseif sep_tail then
      password = text:sub(1, sep_tail - 1)
    else
      plain = true
      password = text:match("^([^\n]*)") or ""
    end
  end
  password = (password or ""):gsub("\n+$", "")

  local fields = {}
  local index = {}
  for line in body:gmatch("[^\n]+") do
    line = line:gsub("\r$", "")
    if line:match("^%s*$") == nil and line:match("^%s*#") == nil then
      local key, value = line:match("^%s*([%w_%.%-]+)%s*:%s*(.*)$")
      if key ~= nil then
        value = unquote(value)
        local lower = key:lower()
        local position = index[lower]
        if position ~= nil then
          fields[position].key = key
          fields[position].value = value
        else
          fields[#fields + 1] = { key = key, value = value }
          index[lower] = #fields
        end
      end
    end
  end

  return { password = password, fields = fields, plain = plain }
end

function M.field_by_key(fields, key)
  if type(key) ~= "string" then
    return nil
  end
  local wanted = key:lower()
  for _, field in ipairs(fields or {}) do
    if field.key:lower() == wanted then
      return field.value
    end
  end
  return nil
end

function M.build_entry(password, fields)
  local lines = {}
  for _, field in ipairs(fields or {}) do
    if type(field.key) == "string" and field.key ~= "" then
      lines[#lines + 1] = field.key .. ": " .. yaml_scalar(field.value)
    end
  end
  if #lines == 0 then
    return password or ""
  end
  return (password or "") .. "\n---\n" .. table.concat(lines, "\n") .. "\n"
end

function M.append_field(raw, key, value)
  local text = (type(raw) == "string" and raw or ""):gsub("\r\n", "\n")
  local line = key .. ": " .. yaml_scalar(value)
  local has_body = text:match("\n%-%-%-\n") ~= nil or text:match("^%-%-%-\n") ~= nil
  text = text:gsub("\n+$", "")
  if has_body then
    return text .. "\n" .. line .. "\n"
  end
  return text .. "\n---\n" .. line .. "\n"
end

local function folder_of(name)
  local folder = name:match("^(.*)/[^/]+$")
  return folder or ""
end

function M.secret_item(name, fields)
  local username = fields ~= nil and M.field_by_key(fields, "username") or nil
  return {
    id = "secret:" .. name,
    source = "secret",
    kind = "secret",
    title = name,
    subtitle = folder_of(name),
    username = username,
    search = username ~= nil and (name .. " " .. username) or name,
    payload = { name = name },
  }
end

function M.text_item(text, ts)
  return {
    id = "clip:" .. tostring(ts) .. ":" .. tostring(M.hash(text)),
    source = "clip",
    kind = "text",
    title = M.preview(text),
    subtitle = "",
    ts = ts,
    payload = { text = text },
  }
end

function M.image_item(image, ts)
  return {
    id = "img:" .. tostring(image.hash),
    source = "clip",
    kind = "image",
    title = "",
    subtitle = "",
    keywords = "image picture screenshot 图片 截图",
    ts = ts,
    image = image,
    payload = { image = image },
  }
end

-- Unit and count for a translated relative time.
function M.age(ts, now)
  if type(ts) ~= "number" then
    return nil
  end
  local seconds = math.max(0, math.floor((now - ts) / 1000))
  if seconds < 60 then
    return { key = "now", count = 0 }
  end
  local minutes = math.floor(seconds / 60)
  if minutes < 60 then
    return { key = "minutes", count = minutes }
  end
  local hours = math.floor(minutes / 60)
  if hours < 48 then
    return { key = "hours", count = hours }
  end
  return { key = "days", count = math.floor(hours / 24) }
end

-- Cut to a character budget without splitting a UTF-8 sequence.
function M.truncate(text, maxChars)
  if type(text) ~= "string" then
    return ""
  end
  if maxChars == nil or #text <= maxChars then
    return text
  end
  if utf8 and utf8.offset then
    local boundary = utf8.offset(text, maxChars + 1)
    if boundary then
      return text:sub(1, boundary - 1)
    end
  end
  return text:sub(1, maxChars)
end

function M.size_label(bytes)
  local value = tonumber(bytes) or 0
  if value < 1024 then
    return tostring(math.floor(value)) .. " B"
  end
  if value < 1024 * 1024 then
    return string.format("%.1f KB", value / 1024)
  end
  return string.format("%.1f MB", value / (1024 * 1024))
end

function M.line_count(text)
  if type(text) ~= "string" or text == "" then
    return 0
  end
  local count = 1
  for _ in text:gmatch("\n") do
    count = count + 1
  end
  return count
end

-- Pinned items first, then newest first, then by id. Returns a new list.
function M.sort_pinned(items)
  local out = {}
  for i, item in ipairs(items or {}) do
    out[i] = item
  end
  table.sort(out, function(a, b)
    local ap = a.pinned == true
    local bp = b.pinned == true
    if ap ~= bp then
      return ap
    end
    local ats = a.ts or 0
    local bts = b.ts or 0
    if ats ~= bts then
      return ats > bts
    end
    return a.id < b.id
  end)
  return out
end

-- Rank one list. With an empty query the caller's order is kept. `score`
-- returns a number for a match and nil otherwise.
function M.filter(items, query, score, limit)
  local max = limit or 100
  local text = trim(query or "")
  local out = {}

  if text == "" then
    for i = 1, math.min(#(items or {}), max) do
      out[i] = items[i]
    end
    return out
  end

  local best = {}
  local function consider(item, haystack)
    if type(haystack) ~= "string" or haystack == "" then
      return
    end
    local value = score(text, haystack)
    if value == nil then
      return
    end
    local current = best[item.id]
    if current == nil or value > current.score then
      best[item.id] = { item = item, score = value }
    end
  end

  for _, item in ipairs(items or {}) do
    consider(item, item.title)
    consider(item, item.subtitle)
    consider(item, item.search)
    consider(item, item.keywords)
    if item.payload then
      consider(item, item.payload.text)
    end
  end

  local ranked = {}
  for _, entry in pairs(best) do
    ranked[#ranked + 1] = entry
  end
  table.sort(ranked, function(a, b)
    local ap = a.item.pinned == true
    local bp = b.item.pinned == true
    if ap ~= bp then
      return ap
    end
    if a.score ~= b.score then
      return a.score > b.score
    end
    local ats = a.item.ts or 0
    local bts = b.item.ts or 0
    if ats ~= bts then
      return ats > bts
    end
    if a.item.title ~= b.item.title then
      return a.item.title < b.item.title
    end
    return a.item.id < b.item.id
  end)

  for i = 1, math.min(#ranked, max) do
    out[i] = ranked[i].item
  end
  return out
end

return M
