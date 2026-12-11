local gopass = dofile("lib/gopass.luau")

local failures, checks = 0, 0

local function eq(name, actual, expected)
  checks = checks + 1
  if actual ~= expected then
    failures = failures + 1
    io.write("FAIL ", name, "\nexpected ", string.format("%q", expected), "\ngot      ", string.format("%q", actual), "\n")
  end
end

local function quote(value)
  return "'" .. tostring(value):gsub("'", "'\\''") .. "'"
end

local function command(argv)
  local parts = {}
  for _, value in ipairs(argv) do parts[#parts + 1] = quote(value) end
  return table.concat(parts, " ")
end

local function run_with_path(dir, argv)
  local handle = assert(io.popen("PATH=" .. quote(dir) .. ":$PATH " .. command(argv), "r"))
  local output = handle:read("*a")
  handle:close()
  return output
end

local dir = os.tmpname()
os.remove(dir)
assert(os.execute("mkdir -p " .. quote(dir)))

local fake = dir .. "/gopass"
local file = assert(io.open(fake, "w"))
file:write([[
#!/bin/sh
full=0
for arg in "$@"; do
  if [ "$arg" = "--password=false" ]; then full=1; fi
done
if [ "$full" = "1" ]; then
  printf 'oldpass\nusername: alice\nnote line\n'
else
  printf 'oldpass\n'
fi
]])
file:close()
assert(os.execute("chmod +x " .. quote(fake)))

local full = "oldpass\nusername: alice\nnote line\n"
eq("show.password=true still yields the full entry", run_with_path(dir, gopass.show_entry_argv("probe/entry")), full)
eq("control without the override yields only the password", run_with_path(dir, { "gopass", "show", "-n", "probe/entry" }), "oldpass\n")

os.execute("rm -rf " .. quote(dir))
io.write(checks, " checks, ", failures, " failures\n")
if failures > 0 then os.exit(1) end
