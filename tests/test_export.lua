-- Tests for :Quantikz export. Run: nvim -l tests/test_export.lua
-- They start the real renderer: $QUANTIKZ_RENDER, or target/release/quantikz-render.
local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
vim.opt.rtp:prepend(root)

local pass, fail = 0, 0
local function check(name, ok, detail)
  if ok then
    pass = pass + 1
  else
    fail = fail + 1
    print("FAIL " .. name .. (detail ~= nil and ("\n     " .. vim.inspect(detail)) or ""))
  end
end

local parser = require("quantikz-preview.parser")
local qp = require("quantikz-preview")
local server = require("quantikz-preview.server")
qp.setup({ preview = false, binary = vim.env.QUANTIKZ_RENDER })

local dir = vim.fn.tempname()
vim.fn.mkdir(dir, "p")
local demo = vim.fn.readfile(root .. "/examples/circuits-demo.tex")
local circuits = parser.parse_buffer(demo)
local qft = circuits[2]
vim.cmd.edit(dir .. "/notes.tex")
vim.api.nvim_buf_set_lines(0, 0, -1, false, demo)

local notes = {}
local real_notify = vim.notify
vim.notify = function(msg, level)
  notes[#notes + 1] = { msg = msg, level = level }
end
local function wait_note(n)
  vim.wait(20000, function()
    return #notes >= n
  end, 20)
  return notes[n]
end
local function read(path)
  local f = io.open(path, "rb")
  if not f then
    return nil
  end
  local d = f:read("*a")
  f:close()
  return d
end

vim.api.nvim_win_set_cursor(0, { qft.env.b_line + 2, 0 })
vim.cmd("Quantikz export " .. dir .. "/qft.svg")
local note = wait_note(1)
local svg = read(dir .. "/qft.svg")
check("export wrote an SVG", svg and svg:find("<svg", 1, true), note)
check(
  "the SVG is all vector: labels are outlines, no bitmaps",
  svg and svg:find("<path", 1, true) and not svg:find("<image", 1, true)
)
check("export reports the path", note and note.msg:find("wrote .*qft%.svg"), note)

qp.export(dir .. "/qft.pdf")
wait_note(2)
local pdf = read(dir .. "/qft.pdf")
check("export wrote a PDF", pdf and pdf:sub(1, 5) == "%PDF-")

qp.export(dir .. "/qft.png")
wait_note(3)
local png = read(dir .. "/qft.png")
check("export wrote a PNG", png and png:sub(2, 4) == "PNG")
local function png_size(data)
  local function u32(i)
    local a, b, c, d = data:byte(i, i + 3)
    return ((a * 256 + b) * 256 + c) * 256 + d
  end
  return u32(17), u32(21)
end
local pw, ph = png_size(png or string.rep("\0", 24))
check("the PNG is drawn at 3 pixels per point", pw > 600 and ph > 150, { pw, ph })

qp.export() -- no path: next to the file, named after the circuit's number
wait_note(4)
check("default name: <file>-circuit<n>.svg", read(dir .. "/notes-circuit2.svg") ~= nil, notes[4])

os.remove(dir .. "/qft.svg")
qp.export(dir .. "/qft") -- no extension: the configured format
wait_note(5)
check("a path without an extension gets .svg", read(dir .. "/qft.svg") ~= nil and notes[5].msg:find("qft%.svg"), notes[5])

qp.export(dir .. "/qft.jpg")
check("an unknown format is refused at once", #notes == 6 and notes[6].msg:find("can't export %.jpg"), notes[6])
qp.export(dir .. "/no/such/folder/x.svg")
check("a missing folder is refused at once", #notes == 7 and notes[7].msg:find("no such folder"), notes[7])

-- a circuit with an error still exports, with a warning
local typo = circuits[6] -- the \gaet typo
vim.api.nvim_win_set_cursor(0, { typo.env.b_line + 2, 0 })
qp.export(dir .. "/typo.svg")
local w = wait_note(8)
check("a circuit with errors exports, with a warning", read(dir .. "/typo.svg") and w and w.level == vim.log.levels.WARN, w)

vim.api.nvim_win_set_cursor(0, { 1, 0 })
qp.export(dir .. "/none.svg")
check("outside a circuit: a message, no file", #notes == 9 and notes[9].msg:find("inside a quantikz") and not read(dir .. "/none.svg"), notes[9])

-- an export queued behind a preview redraw is not dropped by the next redraw
local seen = {}
local circ = parser.to_render(qft, {})
for i = 1, 3 do
  server.request({ circuit = circ, opts = { out = dir .. "/p" .. i .. ".png", scale = 1 } }, function()
    seen[#seen + 1] = "preview" .. i
  end)
  if i == 1 then
    server.request({ cmd = "export", circuit = circ, opts = { out = dir .. "/kept.svg" } }, function(resp)
      seen[#seen + 1] = resp.error and ("export error " .. resp.error) or "export"
    end, true)
  end
end
vim.wait(20000, function()
  return #seen >= 3
end, 20)
check("the export ran, between the first and the last redraw", vim.deep_equal(seen, { "preview1", "export", "preview3" }), seen)

-- stopping the renderer answers an export still waiting
server.request({ circuit = circ, opts = { out = dir .. "/p4.png", scale = 1 } }, function() end)
local answer
server.request({ cmd = "export", circuit = circ, opts = { out = dir .. "/late.svg" } }, function(resp)
  answer = resp
end, true)
server.stop()
check("stop() answers a waiting export with an error", answer and answer.error, answer)

-- a restart keeps the new renderer: the old one's exit doesn't reset it
check("renderer restarts", server.start() and server.running())
server.stop()
check("... and stops", not server.running())
server.start()
server.stop()
server.start()
vim.wait(1500, function()
  return false
end)
check("an old renderer's exit leaves the new one running", server.running(), server.status())

vim.notify = real_notify
server.stop()
vim.fn.delete(dir, "rf")

print(("%d/%d checks passed"):format(pass, pass + fail))
if fail > 0 then
  os.exit(1)
end
