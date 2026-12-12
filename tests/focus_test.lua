local focus = dofile("lib/focus.luau")

local failures, checks = 0, 0

local function check(name, condition)
  checks = checks + 1
  if not condition then
    failures = failures + 1
    io.write("FAIL ", name, "\n")
  end
end

check("focused window", focus.pick_target({
  { id = 1, is_focused = false, focus_timestamp = { secs = 10, nanos = 0 } },
  { id = 2, is_focused = true, focus_timestamp = { secs = 9, nanos = 0 } },
}) == 2)
check("last focus id", focus.pick_target({
  { id = 3, focus_timestamp = { secs = 10, nanos = 1 } },
  { id = 4, focus_timestamp = { secs = 11, nanos = 2 } },
}) == 4)
check("last focus nanos", focus.pick_target({
  { id = 4, focus_timestamp = { secs = 10, nanos = 2 } },
  { id = 5, focus_timestamp = { secs = 10, nanos = 1 } },
}) == 4)
check("null timestamp", focus.pick_target({
  { id = 12, focus_timestamp = nil },
  { id = 4, focus_timestamp = { secs = 5, nanos = 0 } },
}) == 4)
check("no windows", focus.pick_target({}) == nil)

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

local dir42 = dir .. "42"
os.execute("mkdir -p " .. dir42)
handle = assert(io.open(dir42 .. "/niri", "w"))
handle:write("#!/bin/sh\nprintf '%s\\n' '{\"id\":42,\"is_focused\":true}'\n")
handle:close()
os.execute("chmod +x " .. dir42 .. "/niri")

local function exit_code(target, socket, bin)
  local target_arg = target ~= nil and (" " .. tostring(target)) or ""
  local socket_env = socket ~= nil and ("NIRI_SOCKET=" .. socket) or "NIRI_SOCKET=test"
  local _, _, code = os.execute(socket_env .. " PATH=" .. (bin or dir) .. ":$PATH sh " .. dir .. "/check.sh" .. target_arg)
  return code
end

check("matching target", exit_code(4) == 0)
check("mismatched target", exit_code(5) == 3)
check("prefix target", exit_code(4, nil, dir42) == 3)
check("empty target", exit_code(nil) == 3)
check("missing socket", exit_code(4, "") == 3)

handle = assert(io.open(dir .. "/check2.sh", "w"))
handle:write("#!/bin/sh\n" .. focus.check_command("2") .. "\n")
handle:close()
os.execute("chmod +x " .. dir .. "/check2.sh")
local _, _, type_code = os.execute("NIRI_SOCKET=test PATH=" .. dir .. ":$PATH sh " .. dir .. "/check2.sh dummy 4")
check("type target", type_code == 0)

handle = assert(io.open(dir .. "/wait.sh", "w"))
handle:write("#!/bin/sh\n" .. focus.wait_command("1") .. "\n")
handle:close()
os.execute("chmod +x " .. dir .. "/wait.sh")

local function wait_code(target, bin)
  local target_arg = target ~= nil and (" " .. tostring(target)) or ""
  local _, _, code = os.execute("NIRI_SOCKET=test PATH=" .. (bin or dir) .. ":$PATH sh " .. dir .. "/wait.sh" .. target_arg)
  return code
end

check("wait matches", wait_code(4) == 0)
check("wait times out", wait_code(5) == 3)

local dir_delay = dir .. "delay"
os.execute("mkdir -p " .. dir_delay)
handle = assert(io.open(dir_delay .. "/niri", "w"))
handle:write("#!/bin/sh\nn=$(cat " .. dir_delay .. "/count 2>/dev/null || echo 0)\nn=$((n+1))\necho \"$n\" > " .. dir_delay .. "/count\nif [ \"$n\" -lt 2 ]; then printf '%s\\n' '{\"id\":5,\"is_focused\":true}'; else printf '%s\\n' '{\"id\":4,\"is_focused\":true}'; fi\n")
handle:close()
os.execute("chmod +x " .. dir_delay .. "/niri")
check("wait retries", wait_code(4, dir_delay) == 0)

os.execute("rm -rf " .. dir .. " " .. dir42 .. " " .. dir_delay)

if failures > 0 then
  io.write(failures, " failures\n")
  os.exit(1)
end
io.write(checks, " checks, 0 failures\n")
