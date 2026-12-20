-- lazy.nvim runs this after it installs or updates the plugin: it installs
-- the circuit renderer (see lua/quantikz-preview/build.lua). By hand:
--   nvim -l build.lua
local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h")
local build = dofile(root .. "/lua/quantikz-preview/build.lua")
local co, main = coroutine.running()
local log = (co and not main) and coroutine.yield or print
local ok, msg = build.run(root, log)
if not ok then
  error("quantikz-preview: " .. msg, 0)
end
log(msg)
