--!nonstrict

local M = {}

function M.pick_target(windows)
  if type(windows) ~= "table" then return nil end
  local best_id, best_secs, best_nanos = nil, -1, -1
  for _, window in ipairs(windows) do
    if type(window) == "table" then
      if window.is_focused == true and type(window.id) == "number" then return window.id end
      local stamp = window.focus_timestamp
      if type(stamp) == "table" and type(stamp.secs) == "number" and type(stamp.nanos) == "number" then
        if stamp.secs > best_secs or (stamp.secs == best_secs and stamp.nanos > best_nanos) then
          best_id, best_secs, best_nanos = window.id, stamp.secs, stamp.nanos
        end
      end
    end
  end
  return best_id
end

function M.check_command(arg)
  return 'if [ -z "$NIRI_SOCKET" ] || [ -z "$' .. arg .. '" ]; then exit 3; fi; out=$(niri msg --json focused-window 2>/dev/null) || exit 3; printf "%s" "$out" | grep -q \'"id"[[:space:]]*:[[:space:]]*\'"$' .. arg .. '"\'[[:space:]]*[},]\' || exit 3; '
end

return M
