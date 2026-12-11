--!nonstrict

local M = {}

function M.last_focused_id(stdout)
  if type(stdout) ~= "string" then return nil end
  local best_id, best_secs, best_nanos = nil, -1, -1
  for id, secs, nanos in stdout:gmatch('"id"%s*:%s*(%d+).-"focus_timestamp"%s*:%s*{%s*"secs"%s*:%s*(%d+)%s*,%s*"nanos"%s*:%s*(%d+)') do
    local s, n = tonumber(secs), tonumber(nanos)
    if s > best_secs or (s == best_secs and n > best_nanos) then
      best_id, best_secs, best_nanos = tonumber(id), s, n
    end
  end
  return best_id
end

function M.check_command(arg)
  return 'if [ -z "$NIRI_SOCKET" ] || [ -z "$' .. arg .. '" ]; then exit 3; fi; out=$(niri msg --json focused-window 2>/dev/null) || exit 3; printf "%s" "$out" | grep -q \'"id"[[:space:]]*:[[:space:]]*\'"$' .. arg .. '" || exit 3; '
end

return M
