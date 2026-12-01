--!nonstrict
-- Pure item model: gopass names and clipboard text become one kind of list row.
--
-- Nothing here touches the host beyond the scorer passed to `filter`, so the
-- module also runs under plain Lua 5.4 for the unit test.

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

local function folder_of(name)
  local folder = name:match("^(.*)/[^/]+$")
  return folder or ""
end

function M.secret_item(name)
  return {
    id = "secret:" .. name,
    source = "secret",
    title = name,
    subtitle = folder_of(name),
    payload = { name = name },
  }
end

function M.clip_item(text, ts)
  return {
    id = "clip:" .. tostring(ts) .. ":" .. tostring(M.hash(text)),
    source = "clip",
    title = M.preview(text),
    subtitle = "",
    ts = ts,
    payload = { text = text },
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

-- Merge and rank. With an empty query, recent clips come before gopass names.
-- `score(pattern, text)` returns a number for a match and nil otherwise.
function M.filter(secrets, clips, query, score, limit)
  local max = limit or 100
  local out = {}
  local text = trim(query or "")

  if text == "" then
    for _, item in ipairs(clips or {}) do
      out[#out + 1] = item
      if #out >= max then
        return out
      end
    end
    for _, item in ipairs(secrets or {}) do
      out[#out + 1] = item
      if #out >= max then
        return out
      end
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

  for _, item in ipairs(secrets or {}) do
    consider(item, item.title)
  end
  for _, item in ipairs(clips or {}) do
    consider(item, item.title)
    if item.payload and item.payload.text then
      consider(item, item.payload.text)
    end
  end

  local ranked = {}
  for _, entry in pairs(best) do
    ranked[#ranked + 1] = entry
  end
  table.sort(ranked, function(a, b)
    if a.score ~= b.score then
      return a.score > b.score
    end
    local ats = a.item.ts or 0
    local bts = b.item.ts or 0
    if ats ~= bts then
      return ats > bts
    end
    return a.item.title < b.item.title
  end)

  for i = 1, math.min(#ranked, max) do
    out[i] = ranked[i].item
  end
  return out
end

return M
