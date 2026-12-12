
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

eq("hash is stable", model.hash("sesame"), model.hash("sesame"))
check("hash differs", model.hash("a") ~= model.hash("b"))
check("hash stays below 2^32", model.hash(string.rep("x", 5000)) < 4294967296)

local names = model.parse_list("agent/github\npersonal/mail\r\n\n# comment\n  agent/nested/key  \n")
eq("parse count", #names, 3)
eq("parse first", names[1], "agent/github")
eq("parse trims", names[3], "agent/nested/key")
eq("parse rejects non-string", #model.parse_list(nil), 0)

eq("preview collapses whitespace", model.preview("line one\nline\ttwo   three"), "line one line two three")
eq("preview trims", model.preview("   padded   "), "padded")
check("preview truncates", #model.preview(string.rep("x", 500)) <= 124)
eq("preview keeps utf8 whole", model.preview("密码密码密码", 2), "密码...")

eq("truncate keeps short text", model.truncate("abc", 10), "abc")
eq("truncate cuts", model.truncate("abcdef", 3), "abc")
eq("truncate keeps utf8 whole", model.truncate("密码密码", 2), "密码")

eq("age now", model.age(1000, 1500).key, "now")
eq("age minutes", model.age(1000, 1000 + 5 * 60000).count, 5)
eq("age hours", model.age(0, 3 * 3600000).key, "hours")
eq("age days", model.age(0, 3 * 86400000).key, "days")

eq("size bytes", model.size_label(500), "500 B")
eq("size kb", model.size_label(1536), "1.5 KB")
eq("size mb", model.size_label(2 * 1024 * 1024), "2.0 MB")
eq("line count one", model.line_count("a"), 1)
eq("line count three", model.line_count("a\nb\nc"), 3)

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

local pin_small = model.text_item("needle", 100)
pin_small.pinned = true
local free_long = model.text_item("needle needle", 900)
local pinned_first = model.filter({ free_long, pin_small }, "needle", weighted_score, 10)
eq("pinned match wins over score", pinned_first[1].id, pin_small.id)

local entry = model.parse_entry("pw\n---\nusername: steam_alice\nsteamid: 76561198000000001\nemail: alice@example.com\nnote: 主账号\n")
eq("entry password", entry.password, "pw")
eq("entry field count", #entry.fields, 4)
eq("entry not plain", entry.plain, false)
eq("entry username", model.field_by_key(entry.fields, "USERNAME"), "steam_alice")
eq("entry missing field", model.field_by_key(entry.fields, "missing"), nil)

local unicode_entry = model.parse_entry("pw\n---\n用户名: 张三\n邮箱: z@example.com\n")
eq("unicode field count", #unicode_entry.fields, 2)
eq("unicode key name", unicode_entry.fields[1].key, "用户名")
eq("unicode name value", model.field_by_key(unicode_entry.fields, "用户名"), "张三")
eq("unicode email value", model.field_by_key(unicode_entry.fields, "邮箱"), "z@example.com")

local no_colon = model.parse_entry("pw\n---\nusername: alice\njust a line\nemail: a@b\n")
eq("line without colon ignored", #no_colon.fields, 2)
eq("line without colon keeps next field", model.field_by_key(no_colon.fields, "email"), "a@b")

local plain_entry = model.parse_entry("onlypw\n")
eq("plain password", plain_entry.password, "onlypw")
eq("plain has no fields", #plain_entry.fields, 0)
eq("plain flag", plain_entry.plain, true)

local crlf_entry = model.parse_entry("pw\r\n---\r\nusername: x\r\n")
eq("crlf password", crlf_entry.password, "pw")
eq("crlf field", model.field_by_key(crlf_entry.fields, "username"), "x")

local quoted_entry = model.parse_entry('pw\n---\nnote: "a: b"\nquote: \'it\'\n')
eq("quoted colon value", model.field_by_key(quoted_entry.fields, "note"), "a: b")
eq("single quoted value", model.field_by_key(quoted_entry.fields, "quote"), "it")

local empty_body = model.parse_entry("pw\n---\n")
eq("empty body password", empty_body.password, "pw")
eq("empty body fields", #empty_body.fields, 0)
eq("empty body not plain", empty_body.plain, false)

local built = model.build_entry("pw", {
  { key = "username", value = "alice" },
  { key = "note", value = "a: b" },
  { key = "note2", value = "中文" },
})
local built_parsed = model.parse_entry(built)
eq("build roundtrip password", built_parsed.password, "pw")
eq("build roundtrip username", model.field_by_key(built_parsed.fields, "username"), "alice")
eq("build roundtrip colon", model.field_by_key(built_parsed.fields, "note"), "a: b")
eq("build roundtrip chinese", model.field_by_key(built_parsed.fields, "note2"), "中文")
eq("build without fields", model.build_entry("pw", {}), "pw")

local split_plain = model.split_entry("hunter2\nusername: alice\n")
eq("split plain password", split_plain.password, "hunter2")
eq("split plain body", split_plain.body, "username: alice\n")
eq("split plain flag", split_plain.plain, true)
eq("split plain marker", split_plain.marker, "plain")
eq("split plain head", split_plain.head, "hunter2\n")
local split_yaml = model.split_entry("hunter2\n---\nusername: alice\n")
eq("split yaml password", split_yaml.password, "hunter2")
eq("split yaml body", split_yaml.body, "username: alice\n")
eq("split yaml flag", split_yaml.plain, false)
eq("split yaml marker", split_yaml.marker, "separator")
eq("split yaml head", split_yaml.head, "hunter2\n---\n")
local split_leading = model.split_entry("---\nusername: alice\n")
eq("split leading password", split_leading.password, "")
eq("split leading body", split_leading.body, "username: alice\n")
eq("split leading marker", split_leading.marker, "leading")
local split_bare = model.split_entry("---")
eq("split bare password", split_bare.password, "---")
eq("split bare flag", split_bare.plain, true)
eq("split bare marker", split_bare.marker, "bare")
local split_trailing = model.split_entry("hunter2\n---")
eq("split trailing password", split_trailing.password, "hunter2")
eq("split trailing body", split_trailing.body, "")
eq("split trailing marker", split_trailing.marker, "trailing")
local split_single = model.split_entry("hunter2")
eq("split single password", split_single.password, "hunter2")
eq("split single body", split_single.body, "")
eq("split single head", split_single.head, "hunter2")
local split_empty = model.split_entry("")
eq("split empty plain", split_empty.plain, true)
eq("split empty password", split_empty.password, "")
local split_crlf = model.split_entry("hunter2\r\n---\r\nusername: alice\r\n")
eq("split crlf password", split_crlf.password, "hunter2")
eq("split crlf body", split_crlf.body, "username: alice\n")

local appended = model.parse_entry(model.append_field("pw", "username", "alice"))
eq("append password", appended.password, "pw")
eq("append field", model.field_by_key(appended.fields, "username"), "alice")
local appended2 = model.parse_entry(model.append_field("pw\n---\nusername: alice\n", "steamid", "123"))
eq("append second count", #appended2.fields, 2)
eq("append second value", model.field_by_key(appended2.fields, "steamid"), "123")
eq("append field keeps plain body", model.append_field("hunter2\nusername: alice\nrecovery: ABC-123", "newkey", "v"), "hunter2\n---\nusername: alice\nrecovery: ABC-123\nnewkey: v\n")
eq("append field keeps plain trailing newline", model.append_field("hunter2\nusername: alice\nnote\n", "newkey", "v"), "hunter2\n---\nusername: alice\nnote\nnewkey: v\n")
eq("append field keeps plain trailing blank", model.append_field("hunter2\nusername: alice\nnote\n\n", "newkey", "v"), "hunter2\n---\nusername: alice\nnote\n\nnewkey: v\n")
eq("append field keeps yaml trailing blank", model.append_field("hunter2\n---\nusername: alice\n\n", "newkey", "v"), "hunter2\n---\nusername: alice\n\nnewkey: v\n")
eq("append field bare separator", model.append_field("---", "newkey", "v"), "---\nnewkey: v\n")
eq("append field trailing separator", model.append_field("hunter2\n---", "newkey", "v"), "hunter2\n---\nnewkey: v\n")
eq("append field empty entry", model.append_field("", "newkey", "v"), "---\nnewkey: v\n")
eq("append field empty body line", model.append_field("hunter2\n", "newkey", "v"), "hunter2\n---\nnewkey: v\n")
local plain_added = model.parse_entry(model.append_field("hunter2\nusername: alice\nrecovery: ABC-123", "newkey", "v"))
eq("append plain password", plain_added.password, "hunter2")
eq("append plain keeps username", model.field_by_key(plain_added.fields, "username"), "alice")
eq("append plain keeps recovery", model.field_by_key(plain_added.fields, "recovery"), "ABC-123")
eq("append plain adds newkey", model.field_by_key(plain_added.fields, "newkey"), "v")
local bare_added = model.parse_entry(model.append_field("---", "newkey", "v"))
eq("append bare password empty", bare_added.password, "")
eq("append bare has newkey", model.field_by_key(bare_added.fields, "newkey"), "v")
local plain_set, plain_reason = model.set_field("hunter2\nusername: alice\nrecovery: ABC-123", "missing", "newkey", "v")
check("set field on plain reports missing", plain_set == nil and plain_reason == "missing")
eq("delete field keeps trailing blank", model.delete_field("hunter2\n---\nusername: alice\nnote: x\n\n", "note"), "hunter2\n---\nusername: alice\n\n")
eq("set field keeps trailing blank", model.set_field("hunter2\n---\nusername: alice\n\n", "username", "username", "bob"), "hunter2\n---\nusername: bob\n\n")
eq("delete duplicate key removes all", model.delete_field("pw\n---\nusername: alice\nrecovery: 1\nusername: bob\n", "username"), "pw\n---\nrecovery: 1\n")
eq("delete duplicate key case insensitive", model.delete_field("pw\n---\nA: 1\na: 2\n", "A"), "pw\n---\n")
eq("delete duplicate keeps trailing blank", model.delete_field("pw\n---\nusername: a\nusername: b\n\n", "username"), "pw\n---\n\n")
eq("field in entry yaml", model.field_in_entry("pw\n---\nusername: alice\n", "USERNAME"), true)
eq("field in entry plain body", model.field_in_entry("pw\nusername: alice\n", "username"), true)
eq("field in entry ignores target", model.field_in_entry("pw\n---\nusername: alice\n", "username", "username"), false)
eq("field in entry other key", model.field_in_entry("pw\n---\nusername: alice\n", "email"), false)
eq("field in entry comment", model.field_in_entry("pw\n---\n# username: alice\n", "username"), false)
eq("field in entry unicode", model.field_in_entry("pw\n---\n用户名: 张三\n", "用户名"), true)
eq("delete unicode key", model.delete_field("pw\n---\n用户名: 张三\n邮箱: z@example.com\n", "用户名"), "pw\n---\n邮箱: z@example.com\n")
eq("set unicode key", model.set_field("pw\n---\n用户名: 张三\n邮箱: z@example.com\n", "用户名", "用户名", "李四"), "pw\n---\n用户名: \"李四\"\n邮箱: z@example.com\n")
eq("rename unicode key", model.set_field("pw\n---\n用户名: 张三\n邮箱: z@example.com\n", "用户名", "name", "李四"), "pw\n---\nname: \"李四\"\n邮箱: z@example.com\n")
eq("delete key with space", model.delete_field("pw\n---\nuser name: a\nemail: b\n", "user name"), "pw\n---\nemail: b\n")

local dup = model.parse_entry("pw\n---\nA: 1\na: 2\n")
eq("duplicate key count", #dup.fields, 1)
eq("duplicate key last wins", dup.fields[1].value, "2")

local edited = model.set_field("pw\n---\n# keep\nusername: alice\nsteamid: 1\n", "username", "username", "bob")
local edited_parsed = model.parse_entry(edited)
eq("set field password", edited_parsed.password, "pw")
eq("set field value", model.field_by_key(edited_parsed.fields, "username"), "bob")
eq("set field keeps sibling", model.field_by_key(edited_parsed.fields, "steamid"), "1")
check("set field keeps comment", edited:find("# keep", 1, true) ~= nil)

local missing_set, missing_set_reason = model.set_field("pw", "email", "email", "a@b")
check("set field missing reports not found", missing_set == nil and missing_set_reason == "missing")
local edited_case = model.parse_entry(model.set_field("pw\n---\nUSERNAME: alice\n", "username", "username", "bob"))
eq("set field case insensitive", model.field_by_key(edited_case.fields, "username"), "bob")
local edited_quote = model.parse_entry(model.set_field("pw\n---\nnote: old\n", "note", "note", "a: b"))
eq("set field quotes value", model.field_by_key(edited_quote.fields, "note"), "a: b")

local edited_last = model.set_field("pw\n---\nA: 1\na: 2\n", "A", "a", "3")
local edited_last_parsed = model.parse_entry(edited_last)
eq("set field replaces last", edited_last_parsed.fields[1].value, "3")

local removed = model.parse_entry(model.delete_field("pw\n---\nusername: alice\nsteamid: 1\n", "username"))
eq("delete field count", #removed.fields, 1)
eq("delete field keeps sibling", model.field_by_key(removed.fields, "steamid"), "1")
local removed_missing, removed_missing_reason = model.delete_field("pw\n---\nusername: alice\n", "nope")
check("delete field missing reports not found", removed_missing == nil and removed_missing_reason == "missing")
local removed_last = model.parse_entry(model.delete_field("pw\n---\nusername: alice\n", "USERNAME"))
eq("delete field case insensitive", #removed_last.fields, 0)
eq("delete field keeps password", removed_last.password, "pw")

local block = "pw\n---\nnote: |\n  line one\n  key: inside\nemail: a@b\n"
local block_parsed = model.parse_entry(block)
eq("block scalar keeps next field", model.field_by_key(block_parsed.fields, "email"), "a@b")
eq("block scalar hides continuation key", model.field_by_key(block_parsed.fields, "key"), nil)
check("block scalar continuation is not a field", model.field_in_entry(block, "key") == false)
eq("delete block scalar removes continuation", model.delete_field(block, "note"), "pw\n---\nemail: a@b\n")
eq("set block scalar replaces continuation", model.set_field(block, "note", "note", "new"), "pw\n---\nnote: new\nemail: a@b\n")

local changed = model.parse_entry(model.set_password("old\n---\nusername: alice\nemail: a@b\n", "new-pass"))
eq("set password value", changed.password, "new-pass")
eq("set password keeps fields", #changed.fields, 2)
eq("set password keeps username", model.field_by_key(changed.fields, "username"), "alice")
local changed_plain = model.parse_entry(model.set_password("old", "new-pass"))
eq("set password plain", changed_plain.password, "new-pass")
eq("set password plain fields", #changed_plain.fields, 0)
eq("set password keeps a plain body", model.set_password("old\nusername: alice\nnote", "new-pass"), "new-pass\nusername: alice\nnote")
eq("set password keeps a trailing newline body", model.set_password("old\nusername: alice\nnote\n", "new-pass"), "new-pass\nusername: alice\nnote\n")
eq("set password keeps a blank trailing line", model.set_password("old\n---\nusername: alice\n\n", "new-pass"), "new-pass\n---\nusername: alice\n\n")
eq("set password keeps empty head bytes", model.set_password("---\nusername: alice\n", "new-pass"), "new-pass\n---\nusername: alice\n")
eq("set password bare separator", model.set_password("---", "new-pass"), "new-pass\n---")
local changed_empty = model.parse_entry(model.set_password("---\nusername: alice\n", "new-pass"))
eq("set password empty head", changed_empty.password, "new-pass")
eq("set password empty head fields", model.field_by_key(changed_empty.fields, "username"), "alice")
local changed_tail = model.parse_entry(model.set_password("old\n---", "new-pass"))
eq("set password tail separator", changed_tail.password, "new-pass")
local changed_crlf = model.parse_entry(model.set_password("old\r\n---\r\nemail: a@b\r\n", "new-pass"))
eq("set password crlf password", changed_crlf.password, "new-pass")
eq("set password crlf fields", model.field_by_key(changed_crlf.fields, "email"), "a@b")

local user_item = model.secret_item("personal/steam", { { key = "username", value = "steam_demo" } })
eq("secret username", user_item.username, "steam_demo")
check("secret search has username", string.find(user_item.search, "steam_demo", 1, true) ~= nil)

io.write(string.format("%d checks, %d failures\n", checks, failures))
os.exit(failures == 0 and 0 or 1)
