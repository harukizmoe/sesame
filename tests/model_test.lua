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

-- truncate
eq("truncate keeps short text", model.truncate("abc", 10), "abc")
eq("truncate cuts", model.truncate("abcdef", 3), "abc")
eq("truncate keeps utf8 whole", model.truncate("密码密码", 2), "密码")

-- age
eq("age now", model.age(1000, 1500).key, "now")
eq("age minutes", model.age(1000, 1000 + 5 * 60000).count, 5)
eq("age hours", model.age(0, 3 * 3600000).key, "hours")
eq("age days", model.age(0, 3 * 86400000).key, "days")

-- labels
eq("size bytes", model.size_label(500), "500 B")
eq("size kb", model.size_label(1536), "1.5 KB")
eq("size mb", model.size_label(2 * 1024 * 1024), "2.0 MB")
eq("line count one", model.line_count("a"), 1)
eq("line count three", model.line_count("a\nb\nc"), 3)

-- items
local secret = model.secret_item("agent/github")
eq("secret kind", secret.kind, "secret")
eq("secret source", secret.source, "secret")
eq("secret folder", secret.subtitle, "agent")

local text = model.text_item("first clip", 3000)
eq("text kind", text.kind, "text")
eq("text title", text.title, "first clip")

local image = model.image_item({ hash = "abc", path = "/tmp/a.png", size = 10, ext = "png", width = 5, height = 6 }, 4000)
eq("image kind", image.kind, "image")
eq("image id", image.id, "img:abc")

local function substring_score(pattern, corpus)
  if string.find(string.lower(corpus), string.lower(pattern), 1, true) then
    return 1
  end
  return nil
end

local clips = {
  model.text_item("first clip", 3000),
  model.text_item("second clip", 2000),
  model.text_item("third clip", 1000),
}

local empty = model.filter(clips, "", substring_score, 2)
eq("empty query caps", #empty, 2)
eq("empty query keeps order", empty[1].title, "first clip")

local matched = model.filter({ secret, model.secret_item("personal/bank") }, "bank", substring_score, 10)
eq("secret match count", #matched, 1)
eq("secret match title", matched[1].title, "personal/bank")

local long_payload = string.rep("a", 200) .. " needle"
local deep = { model.text_item(long_payload, 4000) }
eq("text matches past the preview", #model.filter(deep, "needle", substring_score, 10), 1)

eq("image matches its label", #model.filter({ image }, "图片", substring_score, 10), 1)
eq("image matches image keyword", #model.filter({ image }, "screenshot", substring_score, 10), 1)

local function weighted_score(pattern, corpus)
  if string.find(string.lower(corpus), string.lower(pattern), 1, true) then
    return #corpus
  end
  return nil
end
local ranked = model.filter({
  model.text_item("short-key", 100),
  model.text_item("much-longer-key-here", 200),
}, "key", weighted_score, 10)
eq("score wins over recency", ranked[1].title, "much-longer-key-here")

local tie = model.filter({
  model.text_item("same", 100),
  model.text_item("same", 200),
}, "same", substring_score, 10)
eq("tie broken by recency", tie[1].ts, 200)

-- sort_pinned
local pin_old = model.text_item("pinned old", 100)
pin_old.pinned = true
local pin_new = model.text_item("pinned new", 300)
pin_new.pinned = true
local free_new = model.text_item("free new", 400)
local free_old = model.text_item("free old", 200)

local mixed = { free_new, pin_old, free_old, pin_new }
local sorted = model.sort_pinned(mixed)
eq("sort_pinned count", #sorted, 4)
eq("sort_pinned pinned first", sorted[1].title, "pinned new")
eq("sort_pinned pinned by recency", sorted[2].title, "pinned old")
eq("sort_pinned unpinned by recency", sorted[3].ts, 400)
eq("sort_pinned old unpinned last", sorted[4].ts, 200)
check("sort_pinned returns a new list", sorted ~= mixed)
eq("sort_pinned leaves input alone", mixed[1].title, "free new")
check("sort_pinned empty", #model.sort_pinned(nil) == 0)

-- a pinned match outranks a better-scoring unpinned one
local pin_small = model.text_item("needle", 100)
pin_small.pinned = true
local free_long = model.text_item("needle needle", 900)
local pinned_first = model.filter({ free_long, pin_small }, "needle", weighted_score, 10)
eq("pinned match wins over score", pinned_first[1].id, pin_small.id)

io.write(string.format("%d checks, %d failures\n", checks, failures))
os.exit(failures == 0 and 0 or 1)
