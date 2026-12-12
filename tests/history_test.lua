package.loaded["./model.luau"] = dofile("lib/model.luau")
local history = dofile("lib/history.luau")

local failures, checks = 0, 0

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

local function texts(list)
  local out = {}
  for i, entry in ipairs(list) do out[i] = entry.text end
  return table.concat(out, ",")
end

local h = {}
history.push_text(h, "alpha", 1, 10, 2)
history.push_text(h, "beta", 2, 10, 2)
eq("newest first", texts(h), "beta,alpha")
history.push_text(h, "alpha", 3, 10, 2)
eq("dedupe moves front", texts(h), "alpha,beta")
eq("dedupe keeps newest timestamp", h[1].ts, 3)
eq("dedupe does not grow", #h, 2)

local pinned = {}
history.push_text(pinned, "a", 1, 10, 2)
history.pin(pinned, 1, true)
history.push_text(pinned, "a", 2, 10, 2)
eq("pin survives dedupe", pinned[1].pinned, true)
history.pin(pinned, 1, true)
eq("pin is idempotent", pinned[1].pinned, true)
history.pin(pinned, 1, false)
eq("unpin clears", pinned[1].pinned, nil)

local limited = {}
for i = 1, 5 do history.push_text(limited, "t" .. i, i, 3, 2) end
eq("trim keeps the limit", #limited, 3)
eq("trim keeps newest", texts(limited), "t5,t4,t3")

local protected = {}
history.push_text(protected, "pinned", 1, 2, 2)
history.pin(protected, 1, true)
history.push_text(protected, "a", 2, 2, 2)
history.push_text(protected, "b", 3, 2, 2)
eq("trim drops unpinned before pinned", texts(protected), "b,pinned")

local all_pinned = {}
for i = 1, 3 do
  history.push_text(all_pinned, "p" .. i, i, 2, 2)
  history.pin(all_pinned, 1, true)
end
eq("all pinned may exceed the limit", #all_pinned, 3)

local images = {}
history.push_image(images, { hash = "a", path = "/a" }, 1, 5, 1)
history.push_image(images, { hash = "b", path = "/b" }, 2, 5, 1)
eq("image limit keeps newest", #images, 1)
eq("image limit keeps newest hash", images[1].image.hash, "b")

local merged = {}
history.push_text(merged, "existing", 1, 10, 2)
local dropped = history.merge(merged, {
  { text = "existing", ts = 2 },
  { text = "new", ts = 3, pinned = true },
  { text = "   ", ts = 4 },
  { text = "bad", ts = "nope" },
  { text = string.rep("x", 20000), ts = 5 },
}, 10, 2)
eq("merge keeps existing", merged[1].text, "existing")
eq("merge adds new", merged[2].text, "new")
eq("merge preserves pin", merged[2].pinned, true)
eq("merge skips whitespace", #merged, 3)
eq("merge accepts legacy 20k text", #merged[3].text, 20000)
eq("merge dropped nothing", #dropped, 0)

check("valid rows empty", history.valid_rows({}) == true)
check("valid rows object", history.valid_rows({ a = 1 }) == false)
check("valid rows bad timestamp", history.valid_rows({ { text = "x", ts = "1" } }) == false)
check("valid rows legacy size", history.valid_rows({ { text = string.rep("x", 65536), ts = 1 } }) == true)
check("valid rows over legacy size", history.valid_rows({ { text = string.rep("x", 65537), ts = 1 } }) == false)

check("accepts 16k", history.accepts_text(string.rep("x", 16384)) == true)
check("rejects over 16k", history.accepts_text(string.rep("x", 16385)) == false)
check("rejects blank", history.accepts_text(" \n ") == false)
check("rejects empty", history.accepts_text("") == false)

local published = history.publish({
  { text = "one", ts = 1, pinned = true },
  { image = { hash = "h", path = "/p", size = 2, ext = "png", width = 3, height = 4 }, ts = 2 },
})
eq("publish text", published[1].text, "one")
eq("publish pin", published[1].pinned, true)
eq("publish image path", published[2].image.path, "/p")
eq("publish image width", published[2].image.width, 3)
eq("publish omits false pin", published[2].pinned, nil)

local rows = history.rows({ { text = "one", ts = 1, pinned = true }, { image = { hash = "h" }, ts = 2 } })
eq("rows keeps text only", #rows, 1)
eq("rows keeps pin", rows[1].pinned, true)

local dropped_entry = history.drop({ { text = "x", ts = 1 } }, 1)
eq("drop returns entry", dropped_entry.text, "x")

if failures > 0 then
  io.write(failures, " failures\n")
  os.exit(1)
end
io.write(checks, " checks, 0 failures\n")
