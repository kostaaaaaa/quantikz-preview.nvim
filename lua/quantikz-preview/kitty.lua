-- kitty graphics protocol client for the preview float. Images are shown with
-- Unicode placeholders (U+10EEEE): their colour names the image and their
-- diacritics give the cell's row and column, so the image moves and hides with
-- the window like text. https://sw.kovidgoyal.net/kitty/graphics-protocol/

local M = {}

local PLACEHOLDER = vim.fn.nr2char(0x10EEEE)

-- kitty's rowcolumn-diacritics.txt: the n-th mark encodes the number n - 1.
-- stylua: ignore
local DIACRITICS = {
  0x0305, 0x030D, 0x030E, 0x0310, 0x0312, 0x033D, 0x033E, 0x033F, 0x0346, 0x034A, 0x034B, 0x034C, 0x0350,
  0x0351, 0x0352, 0x0357, 0x035B, 0x0363, 0x0364, 0x0365, 0x0366, 0x0367, 0x0368, 0x0369, 0x036A, 0x036B,
  0x036C, 0x036D, 0x036E, 0x036F, 0x0483, 0x0484, 0x0485, 0x0486, 0x0487, 0x0592, 0x0593, 0x0594, 0x0595,
  0x0597, 0x0598, 0x0599, 0x059C, 0x059D, 0x059E, 0x059F, 0x05A0, 0x05A1, 0x05A8, 0x05A9, 0x05AB, 0x05AC,
  0x05AF, 0x05C4, 0x0610, 0x0611, 0x0612, 0x0613, 0x0614, 0x0615, 0x0616, 0x0617, 0x0657, 0x0658, 0x0659,
  0x065A, 0x065B, 0x065D, 0x065E, 0x06D6, 0x06D7, 0x06D8, 0x06D9, 0x06DA, 0x06DB, 0x06DC, 0x06DF, 0x06E0,
  0x06E1, 0x06E2, 0x06E4, 0x06E7, 0x06E8, 0x06EB, 0x06EC, 0x0730, 0x0732, 0x0733, 0x0735, 0x0736, 0x073A,
  0x073D, 0x073F, 0x0740, 0x0741, 0x0743, 0x0745, 0x0747, 0x0749, 0x074A, 0x07EB, 0x07EC, 0x07ED, 0x07EE,
  0x07EF, 0x07F0, 0x07F1, 0x07F3, 0x0816, 0x0817, 0x0818, 0x0819, 0x081B, 0x081C, 0x081D, 0x081E, 0x081F,
  0x0820, 0x0821, 0x0822, 0x0823, 0x0825, 0x0826, 0x0827, 0x0829, 0x082A, 0x082B, 0x082C, 0x082D, 0x0951,
  0x0953, 0x0954, 0x0F82, 0x0F83, 0x0F86, 0x0F87, 0x135D, 0x135E, 0x135F, 0x17DD, 0x193A, 0x1A17, 0x1A75,
  0x1A76, 0x1A77, 0x1A78, 0x1A79, 0x1A7A, 0x1A7B, 0x1A7C, 0x1B6B, 0x1B6D, 0x1B6E, 0x1B6F, 0x1B70, 0x1B71,
  0x1B72, 0x1B73, 0x1CD0, 0x1CD1, 0x1CD2, 0x1CDA, 0x1CDB, 0x1CE0, 0x1DC0, 0x1DC1, 0x1DC3, 0x1DC4, 0x1DC5,
  0x1DC6, 0x1DC7, 0x1DC8, 0x1DC9, 0x1DCB, 0x1DCC, 0x1DD1, 0x1DD2, 0x1DD3, 0x1DD4, 0x1DD5, 0x1DD6, 0x1DD7,
  0x1DD8, 0x1DD9, 0x1DDA, 0x1DDB, 0x1DDC, 0x1DDD, 0x1DDE, 0x1DDF, 0x1DE0, 0x1DE1, 0x1DE2, 0x1DE3, 0x1DE4,
  0x1DE5, 0x1DE6, 0x1DFE, 0x20D0, 0x20D1, 0x20D4, 0x20D5, 0x20D6, 0x20D7, 0x20DB, 0x20DC, 0x20E1, 0x20E7,
  0x20E9, 0x20F0, 0x2CEF, 0x2CF0, 0x2CF1, 0x2DE0, 0x2DE1, 0x2DE2, 0x2DE3, 0x2DE4, 0x2DE5, 0x2DE6, 0x2DE7,
  0x2DE8, 0x2DE9, 0x2DEA, 0x2DEB, 0x2DEC, 0x2DED, 0x2DEE, 0x2DEF, 0x2DF0, 0x2DF1, 0x2DF2, 0x2DF3, 0x2DF4,
  0x2DF5, 0x2DF6, 0x2DF7, 0x2DF8, 0x2DF9, 0x2DFA, 0x2DFB, 0x2DFC, 0x2DFD, 0x2DFE, 0x2DFF, 0xA66F, 0xA67C,
  0xA67D, 0xA6F0, 0xA6F1, 0xA8E0, 0xA8E1, 0xA8E2, 0xA8E3, 0xA8E4, 0xA8E5, 0xA8E6, 0xA8E7, 0xA8E8, 0xA8E9,
  0xA8EA, 0xA8EB, 0xA8EC, 0xA8ED, 0xA8EE, 0xA8EF, 0xA8F0, 0xA8F1, 0xAAB0, 0xAAB2, 0xAAB3, 0xAAB7, 0xAAB8,
  0xAABE, 0xAABF, 0xAAC1, 0xFE20, 0xFE21, 0xFE22, 0xFE23, 0xFE24, 0xFE25, 0xFE26, 0x10A0F, 0x10A38,
  0x1D185, 0x1D186, 0x1D187, 0x1D188, 0x1D189, 0x1D1AA, 0x1D1AB, 0x1D1AC, 0x1D1AD, 0x1D242, 0x1D243, 0x1D244,
}
M.MAX_CELLS = #DIACRITICS -- the most rows/columns placeholders can address

local marks = setmetatable({}, {
  __index = function(t, n)
    local ch = vim.fn.nr2char(DIACRITICS[n + 1])
    rawset(t, n, ch)
    return ch
  end,
})

-- Image ids: the placeholder's colour carries the low bits (24 with
-- 'termguicolors', else 8) and a third diacritic the top byte. The top byte
-- keeps clear of snacks.nvim's ids; the pid keeps two Neovims apart.
local ID_HIGH = 0x6E

--- The two image ids frames alternate between.
function M.ids()
  local pid = vim.fn.getpid()
  if vim.o.termguicolors then
    local low = (pid % 0x7FFFFF) * 2 + 2
    return { ID_HIGH * 0x1000000 + low, ID_HIGH * 0x1000000 + low + 1 }
  end
  -- 256 colours: palette index 16..255 (0..15 are remapped by many themes)
  local low = 16 + (pid % 120) * 2
  return { ID_HIGH * 0x1000000 + low, ID_HIGH * 0x1000000 + low + 1 }
end

function M.supported()
  local term = vim.env.TERM or ""
  return vim.env.KITTY_WINDOW_ID ~= nil
    or term:find("kitty", 1, true) ~= nil
    or term:find("ghostty", 1, true) ~= nil
    or vim.env.GHOSTTY_RESOURCES_DIR ~= nil
end

local function remote()
  return vim.env.SSH_CONNECTION ~= nil or vim.env.SSH_CLIENT ~= nil or vim.env.SSH_TTY ~= nil
end

local tmux_ready = false
local function write(data)
  if vim.env.TMUX then
    if not tmux_ready then
      tmux_ready = true
      pcall(vim.fn.system, { "tmux", "set", "-p", "allow-passthrough", "all" })
    end
    data = "\27Ptmux;" .. data:gsub("\27", "\27\27") .. "\27\\"
  end
  if vim.api.nvim_ui_send then
    vim.api.nvim_ui_send(data)
  else
    io.stdout:write(data)
  end
end

local function request(keys, payload)
  local parts = {}
  for k, v in pairs(keys) do
    parts[#parts + 1] = k .. "=" .. v
  end
  table.sort(parts)
  write("\27_G" .. table.concat(parts, ",") .. (payload and (";" .. payload) or "") .. "\27\\")
end

M._request = request -- for tests

local CHUNK = 4096

--- Send the PNG at `path` as image `id`, placed over cols x rows placeholder
--- cells. Replaces any image with that id; q=2 turns off kitty's replies.
function M.show(id, path, cols, rows)
  local keys = { a = "T", U = 1, f = 100, i = id, c = cols, r = rows, q = 2 }
  if not remote() then
    -- kitty reads the file itself; only the path goes through the tty
    keys.t = "f"
    request(keys, vim.base64.encode(path))
    return true
  end
  local fd = io.open(path, "rb")
  if not fd then
    return false
  end
  local data = vim.base64.encode(fd:read("*a"))
  fd:close()
  keys.t = "d"
  local n = math.max(1, math.ceil(#data / CHUNK))
  for k = 1, n do
    local chunk = data:sub((k - 1) * CHUNK + 1, k * CHUNK)
    if k == 1 then
      keys.m = n > 1 and 1 or 0
      request(keys, chunk)
    else
      request({ m = k < n and 1 or 0, q = 2 }, chunk)
    end
  end
  return true
end

--- Free an image and its placements.
function M.delete(id)
  request({ a = "d", d = "I", i = id, q = 2 })
end

--- Highlight group whose foreground colour names image `id` to kitty.
function M.hl(id)
  local low = id % 0x1000000
  local name = ("QuantikzPreviewImage%d"):format(low)
  if vim.o.termguicolors then
    vim.api.nvim_set_hl(0, name, { fg = low, nocombine = true })
  else
    vim.api.nvim_set_hl(0, name, { ctermfg = low % 256, nocombine = true })
  end
  return name
end

--- Placeholder text for a cols x rows image: one line per row.
function M.lines(id, cols, rows)
  local high = marks[math.floor(id / 0x1000000) % 256]
  local lines = {}
  for r = 0, rows - 1 do
    local row = marks[r]
    local cells = {}
    for c = 0, cols - 1 do
      cells[c + 1] = PLACEHOLDER .. row .. marks[c] .. high
    end
    lines[r + 1] = table.concat(cells)
  end
  return lines
end

local cell ---@type {w: number, h: number}?

--- Size of one terminal cell in pixels, from the tty (TIOCGWINSZ).
function M.cell_size()
  if cell then
    return cell
  end
  local ok, ffi = pcall(require, "ffi")
  if ok then
    -- pcall: another plugin may have declared ioctl already
    pcall(ffi.cdef, [[
      typedef struct { unsigned short row, col, xpixel, ypixel; } quantikz_preview_winsize;
      int ioctl(int, int, ...);
    ]])
    local req = (vim.fn.has("mac") == 1 or vim.fn.has("bsd") == 1) and 0x40087468 or 0x5413
    for _, fd in ipairs({ 1, 2, 0 }) do
      local got, ws = pcall(ffi.new, "quantikz_preview_winsize")
      if got and ffi.C.ioctl(fd, req, ws) == 0 and ws.col > 0 and ws.row > 0 and ws.xpixel > 0 and ws.ypixel > 0 then
        cell = { w = ws.xpixel / ws.col, h = ws.ypixel / ws.row }
        return cell
      end
    end
  end
  return { w = 9, h = 18 } -- unknown: a guess, not cached
end

--- Forget the cached size (the terminal or its font was resized).
function M.reset_cell_size()
  cell = nil
end

return M
