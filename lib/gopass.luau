--!nonstrict

local M = {}

function M.show_entry_argv(name)
  return { "gopass", "show", "-n", name }
end

return M
