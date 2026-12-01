-- Run with: lua5.4 tests/model_test.lua
-- The model is plain Lua on purpose, so it runs without the Noctalia host.

local model = dofile("lib/model.luau")

local failures = 0
local checks = 0

local function check(name, condition, detail)
  checks = checks + 1
  if not condition then
    failures = failures + 1
    io.write("FAIL ", name, detail and (" — " .. detail) or "", "\n")
  end
end

local function eq(name, actual, expected)
  check(name, actual == expected, string.format("expected %s, got %s", tostring(expected), tostring(actual)))
end

-- hash
eq("hash is stable", model.hash("sesame"), model.hash("sesame"))
check("hash differs", model.hash("a") ~= model.hash("b"))
check("hash stays below 2^32", model.hash(string.rep("x", 5000)) < 4294967296)

-- parse_list
local names = model.parse_list("agent/github\npersonal/mail\r\n\n# comment\n  agent/nested/key  \n")
eq("parse count", #names, 3)
eq("parse first", names[1], "agent/github")
eq("parse trims", names[3], "agent/nested/key")
eq("parse rejects non-string", #model.parse_list(nil), 0)

-- preview
eq("preview collapses whitespace", model.preview("line one\nline\ttwo   three"), "line one line two three")
eq("preview trims", model.preview("   padded   "), "padded")
check("preview truncates", #model.preview(string.rep("x", 500)) <= 124)
eq("preview keeps utf8 whole", model.preview("密码密码密码", 2), "密码...")

-- age
eq("age now", model.age(1000, 1500).key, "now")
eq("age minutes", model.age(1000, 1000 + 5 * 60000).count, 5)
eq("age hours", model.age(0, 3 * 3600000).key, "hours")
eq("age days", model.age(0, 3 * 86400000).key, "days")

-- filter
local secrets = {
  model.secret_item("agent/github"),
  model.secret_item("personal/bank"),
  model.secret_item("agent/router"),
}
local clips = {
  model.clip_item("first clip", 3000),
  model.clip_item("second clip", 2000),
  model.clip_item("third clip", 1000),
}

local function substring_score(pattern, text)
  if string.find(string.lower(text), string.lower(pattern), 1, true) then
    return 1
  end
  return nil
end

local empty = model.filter(secrets, clips, "", substring_score, 4)
eq("empty query caps", #empty, 4)
eq("empty query clips first", empty[1].source, "clip")
eq("empty query clip order", empty[1].title, "first clip")
eq("empty query continues with secrets", empty[4].source, "secret")

local matched = model.filter(secrets, clips, "bank", substring_score, 10)
eq("secret match count", #matched, 1)
eq("secret match title", matched[1].title, "personal/bank")

local long_payload = string.rep("a", 200) .. " needle"
local deep = { model.clip_item(long_payload, 4000) }
local deep_match = model.filter({}, deep, "needle", substring_score, 10)
eq("clip matches past the preview", #deep_match, 1)

local function weighted_score(pattern, text)
  if string.find(string.lower(text), string.lower(pattern), 1, true) then
    return #text
  end
  return nil
end
local ranked = model.filter({ model.secret_item("a-key") }, {
  model.clip_item("short-key", 100),
  model.clip_item("much-longer-key-here", 200),
}, "key", weighted_score, 10)
eq("score wins over recency", ranked[1].title, "much-longer-key-here")

local tie = model.filter({}, {
  model.clip_item("same", 100),
  model.clip_item("same", 200),
}, "same", substring_score, 10)
eq("tie broken by recency", tie[1].ts, 200)

io.write(string.format("%d checks, %d failures\n", checks, failures))
os.exit(failures == 0 and 0 or 1)
