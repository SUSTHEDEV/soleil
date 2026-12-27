-- plainmod.lua — fixture for the .lua inference tier
local M = {}
M.alpha = function(s) return s end
function M.beta(n, m) return n end
return M
