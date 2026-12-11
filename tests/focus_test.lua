local focus = dofile("lib/focus.luau")

local failures, checks = 0, 0

local function check(name, condition)
  checks = checks + 1
  if not condition then
    failures = failures + 1
    io.write("FAIL ", name, "\n")
  end
end

check("last focus id", focus.last_focused_id('[{"id":3,"focus_timestamp":{"secs":10,"nanos":1}},{"id":4,"focus_timestamp":{"secs":11,"nanos":2}}]') == 4)
check("last focus nanos", focus.last_focused_id('[{"id":4,"focus_timestamp":{"secs":10,"nanos":2}},{"id":5,"focus_timestamp":{"secs":10,"nanos":1}}]') == 4)
check("no focus windows", focus.last_focused_id("[]") == nil)

local handle = assert(io.popen("mktemp -d"))
local dir = handle:read("*l")
handle:close()
assert(type(dir) == "string" and dir ~= "")
handle = assert(io.open(dir .. "/niri", "w"))
handle:write("#!/bin/sh\nprintf '%s\\n' '{\"id\":4,\"is_focused\":true}'\n")
handle:close()
os.execute("chmod +x " .. dir .. "/niri")
handle = assert(io.open(dir .. "/check.sh", "w"))
handle:write("#!/bin/sh\n" .. focus.check_command("1") .. "\n")
handle:close()
os.execute("chmod +x " .. dir .. "/check.sh")

local function exit_code(target, socket)
  local target_arg = target ~= nil and (" " .. tostring(target)) or ""
  local socket_env = socket ~= nil and ("NIRI_SOCKET=" .. socket) or "NIRI_SOCKET=test"
  local _, _, code = os.execute(socket_env .. " PATH=" .. dir .. ":$PATH sh " .. dir .. "/check.sh" .. target_arg)
  return code
end

check("matching target", exit_code(4) == 0)
check("mismatched target", exit_code(5) == 3)
check("empty target", exit_code(nil) == 3)
check("missing socket", exit_code(4, "") == 3)

handle = assert(io.open(dir .. "/check2.sh", "w"))
handle:write("#!/bin/sh\n" .. focus.check_command("2") .. "\n")
handle:close()
os.execute("chmod +x " .. dir .. "/check2.sh")
local _, _, type_code = os.execute("NIRI_SOCKET=test PATH=" .. dir .. ":$PATH sh " .. dir .. "/check2.sh dummy 4")
check("type target", type_code == 0)

os.execute("rm -rf " .. dir)

if failures > 0 then
  io.write(failures, " failures\n")
  os.exit(1)
end
io.write(checks, " checks, 0 failures\n")
