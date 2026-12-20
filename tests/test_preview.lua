-- Tests for the kitty display path: nvim -l tests/test_preview.lua
-- Captures what would be sent to the terminal and checks the order of events:
-- every frame's image must reach kitty before the placeholders that show it.

local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
vim.opt.rtp:prepend(root)
vim.env.KITTY_WINDOW_ID = vim.env.KITTY_WINDOW_ID or "1"
vim.env.SSH_CONNECTION, vim.env.SSH_CLIENT, vim.env.SSH_TTY, vim.env.TMUX = nil, nil, nil, nil
vim.o.termguicolors = true

local pass, fail = 0, 0
local function check(name, ok, detail)
  if ok then
    pass = pass + 1
  else
    fail = fail + 1
    print("FAIL " .. name .. (detail ~= nil and ("\n     " .. vim.inspect(detail)) or ""))
  end
end

local sent = {}
vim.api.nvim_ui_send = function(data)
  sent[#sent + 1] = data
end
local function commands()
  local out = {}
  for _, d in ipairs(sent) do
    for keys, payload in d:gmatch("\27_G([^;\27]*);?([^\27]*)\27\\") do
      local t = {}
      for k, v in keys:gmatch("(%w+)=([^,]+)") do
        t[k] = v
      end
      t.payload = payload
      out[#out + 1] = t
    end
  end
  return out
end

local kitty = require("quantikz-preview.kitty")
local preview = require("quantikz-preview.float")

-- placeholders --------------------------------------------------------------
local ids = kitty.ids()
check("two distinct ids", ids[1] ~= ids[2])
check("ids carry the top byte 0x6E", math.floor(ids[1] / 0x1000000) == 0x6E)
local lines = kitty.lines(ids[1], 5, 3)
check("one line per row", #lines == 3)
local cps = vim.fn.str2list(lines[2])
check("4 code points per cell", #cps == 20, #cps)
check("cell starts with U+10EEEE", cps[1] == 0x10EEEE and cps[5] == 0x10EEEE)
check("row 1 / col 4 diacritics", cps[18] == 0x030D and cps[19] == 0x0312, { cps[18], cps[19] })
check("third diacritic is the top byte (mark 110 = U+0818)", cps[4] == 0x0818 and cps[20] == 0x0818, cps[4])
check("a placeholder row is cols cells wide", vim.fn.strdisplaywidth(lines[1]) == 5)
local hl = vim.api.nvim_get_hl(0, { name = kitty.hl(ids[1]) })
check("highlight fg is the low 24 bits of the id", hl.fg == ids[1] % 0x1000000, hl)

-- a frame ---------------------------------------------------------------------
local png = vim.fn.tempname() .. ".png"
vim.fn.writefile({ "not really a png" }, png)
local src = vim.api.nvim_get_current_win()
vim.api.nvim_buf_set_lines(0, 0, -1, false, vim.fn["repeat"]({ "x" }, 40))
local view = { cursor_row = 30, env_top = 28, env_bottom = 34 }

local order = {}
local real_set_lines = vim.api.nvim_buf_set_lines
vim.api.nvim_buf_set_lines = function(b, ...)
  if b == (preview.is_open() and vim.api.nvim_win_get_buf(preview.win()) or -1) or b ~= vim.api.nvim_get_current_buf() then
    order[#order + 1] = { "lines", #sent }
  end
  return real_set_lines(b, ...)
end

preview.show(src, png, 12, 4, view)
local cmds = commands()
check("first frame: one transmit", #cmds == 1, cmds)
local t = cmds[1] or {}
check("transmit and place at once (a=T, U=1)", t.a == "T" and t.U == "1", t)
check("kitty reads the file itself (t=f)", t.t == "f" and vim.base64.decode(t.payload) == png, t)
check("placement is 12x4 cells", t.c == "12" and t.r == "4", t)
check("no replies from kitty (q=2)", t.q == "2", t)
check("image sent before its placeholders", order[1] and order[1][2] == 1, order)
check("float opened", preview.is_open())
local pbuf = vim.api.nvim_win_get_buf(preview.win())
local plines = vim.api.nvim_buf_get_lines(pbuf, 0, -1, false)
check("float holds 4 placeholder rows", #plines == 4 and vim.fn.strdisplaywidth(plines[1]) == 12)
local cfg = vim.api.nvim_win_get_config(preview.win())
check("float is 12x4", cfg.width == 12 and cfg.height == 4, cfg)
local function texts()
  local all = {}
  for _, m in ipairs(vim.api.nvim_buf_get_extmarks(pbuf, -1, 0, -1, { details = true })) do
    for _, vt in ipairs(m[4].virt_text or {}) do
      all[#all + 1] = vt[1]
    end
  end
  return all
end
check("no virtual text (no loading line)", #texts() == 0, texts())
local first_id = tonumber(t.i)

-- second frame: the other id, and the old one stays until the next frame
preview.show(src, png, 14, 5, view)
cmds = commands()
check("second frame: one more transmit", #cmds == 2)
local id2 = tonumber(cmds[2].i)
check("frames alternate ids", id2 ~= first_id and (id2 == ids[1] or id2 == ids[2]), { first_id, id2 })
check("nothing deleted between frames", not vim.iter(cmds):any(function(c) return c.a == "d" end))
local m = vim.api.nvim_buf_get_extmarks(pbuf, -1, 0, -1, { details = true })
check("placeholders now name the new id", #m == 1 and m[1][4].hl_group == kitty.hl(id2), m)
cfg = vim.api.nvim_win_get_config(preview.win())
check("float resized to 14x5", cfg.width == 14 and cfg.height == 5, cfg)

preview.show(src, png, 14, 5, view)
cmds = commands()
check("third frame reuses the first id", tonumber(cmds[3].i) == first_id)

-- closing frees both images
preview.close()
cmds = commands()
local deleted = {}
for _, c in ipairs(cmds) do
  if c.a == "d" then
    check("delete frees the data (d=I)", c.d == "I")
    deleted[tonumber(c.i)] = true
  end
end
check("close frees both ids", deleted[ids[1]] and deleted[ids[2]], deleted)
check("float closed", not preview.is_open())

-- ssh: the bytes go through the tty in chunks
vim.env.SSH_CONNECTION = "1 2 3 4"
local big = vim.fn.tempname() .. ".png"
local fd = assert(io.open(big, "wb"))
fd:write(string.rep("\137PNG", 3000))
fd:close()
sent = {}
kitty.show(ids[1], big, 3, 2)
cmds = commands()
check("remote: chunked (m=1 ... m=0)", #cmds > 1 and cmds[1].m == "1" and cmds[#cmds].m == "0", #cmds)
check("remote: direct data (t=d)", cmds[1].t == "d")
local data = {}
for _, c in ipairs(cmds) do
  data[#data + 1] = c.payload
end
check("remote: data intact", vim.base64.decode(table.concat(data)) == string.rep("\137PNG", 3000))
vim.env.SSH_CONNECTION = nil

-- which edge the float goes on -------------------------------------------------
-- a 40-row window and a float 8 rows tall (10 with its border)
local function side(current, top, bottom, cursor)
  return preview.pick_side(current, { env_top = top, env_bottom = bottom, cursor_row = cursor or top }, 40, 8)
end
check("circuit near the top: float at the bottom", side(nil, 3, 9) == "bottom")
check("circuit near the bottom: float at the top", side(nil, 30, 36) == "top")
check("equal room: bottom", side(nil, 15, 26) == "bottom")
check("stays on its side while the circuit is clear", side("top", 12, 18) == "top")
check("moves when the circuit runs under it", side("top", 6, 12) == "bottom")
check("a circuit just clear of the top float", side("top", 11, 20) == "top" and side("top", 10, 20) == "bottom")
check("a circuit just clear of the bottom float", side("bottom", 20, 30) == "bottom" and side("bottom", 20, 31) == "top")
check("a circuit filling the window: away from the cursor", side(nil, 1, 40, 35) == "top" and side(nil, 1, 40, 5) == "bottom")
check("filling the window: stays until the cursor gets there", side("top", 1, 40, 15) == "top")
check("filling the window: moves when the cursor gets there", side("top", 1, 40, 6) == "bottom")
check("a circuit running past both edges", side(nil, -5, 60, 30) == "top")

-- place() moves an open float, without a new frame
sent = {}
preview.show(src, png, 12, 4, { env_top = 30, env_bottom = 34, cursor_row = 31 })
local before = #commands()
check("opened at the top, away from the circuit", vim.api.nvim_win_get_config(preview.win()).row == 0)
preview.place({ env_top = 2, env_bottom = 6, cursor_row = 3 }) -- scrolled up under the float
local wh = vim.api.nvim_win_get_height(src)
check("place() moved it to the bottom", vim.api.nvim_win_get_config(preview.win()).row == wh - 4 - 2)
check("place() sent nothing to kitty", #commands() == before)
check("src_win() names the source window", preview.src_win() == src)
preview.close()
check("src_win() is nil once closed", preview.src_win() == nil)

-- where the circuit is on screen --------------------------------------------------
-- screen_view must agree with Neovim's own screenpos() for lines on screen
local screen_view = require("quantikz-preview")._screen_view
local function screen_row(lnum) -- 1-based buffer line -> row in the window
  local info = vim.fn.getwininfo(src)[1]
  local p = vim.fn.screenpos(src, lnum, 1)
  return p.row > 0 and p.row - info.winrow + 1 or nil
end
local function last_row(lnum) -- the row of a line's last character
  local info = vim.fn.getwininfo(src)[1]
  local text = vim.api.nvim_buf_get_lines(0, lnum - 1, lnum, false)[1]
  local p = vim.fn.screenpos(src, lnum, math.max(1, #text))
  return p.row > 0 and p.row - info.winrow + 1 or nil
end
vim.o.lines = 70 -- room for every case's last row, so each one is compared
local long = string.rep("a b ", 60) -- wraps over 3-4 rows
local text = {}
for i = 1, 80 do
  text[i] = (i % 4 == 0) and long or ("line " .. i)
end
vim.api.nvim_buf_set_lines(0, 0, -1, false, text)
vim.wo[src].wrap = true
local vns = vim.api.nvim_create_namespace("test.virt")
vim.api.nvim_buf_set_extmark(0, vns, 13, 0, { virt_lines = { { { "virt below" } }, { { "virt below 2" } } } })
vim.api.nvim_buf_set_extmark(0, vns, 21, 0, { virt_lines = { { { "virt above" } } }, virt_lines_above = true })

local function agree(name, env, lnum)
  vim.api.nvim_win_set_cursor(src, { lnum, 0 })
  local v = screen_view(src, env)
  local want_top, want_bottom = screen_row(env.b_line + 1), last_row(env.end_line + 1)
  check(name .. ": top row", want_top == nil or v.env_top == want_top, { got = v.env_top, want = want_top })
  check(name .. ": bottom row", want_bottom == nil or v.env_bottom == want_bottom, { got = v.env_bottom, want = want_bottom })
  check(name .. ": cursor row", v.cursor_row == vim.api.nvim_win_call(src, vim.fn.winline))
  return v
end
vim.fn.winrestview({ topline = 1 })
local v = agree("wrapped lines and virtual lines", { b_line = 9, end_line = 16 }, 12)
check("wrapping is counted (8 lines take more than 8 rows)", v.env_bottom - v.env_top + 1 > 8, v)
vim.fn.winrestview({ topline = 12 })
agree("after scrolling", { b_line = 17, end_line = 23 }, 20)
vim.fn.winrestview({ topline = 22, topfill = 1 })
agree("filler line above the top line", { b_line = 21, end_line = 26 }, 24)
vim.fn.winrestview({ topline = 30 })
v = agree("circuit starting above the window", { b_line = 25, end_line = 34 }, 31)
check("its top row is above the window", v.env_top < 1, v)
vim.fn.winrestview({ topline = 1 })
v = agree("circuit ending below the window", { b_line = 5, end_line = 78 }, 8)
check("its bottom row is past the window", v.env_bottom > vim.api.nvim_win_get_height(src), v)
-- a closed fold takes one row
vim.wo[src].foldmethod = "manual"
vim.api.nvim_win_call(src, function()
  vim.cmd("3,7fold")
end)
vim.fn.winrestview({ topline = 1 })
agree("a closed fold above the circuit", { b_line = 9, end_line = 12 }, 11)
vim.api.nvim_win_call(src, function()
  vim.cmd("normal! zE")
end)
-- 'smoothscroll': the top line partly scrolled away
vim.wo[src].smoothscroll = true
vim.api.nvim_win_set_cursor(src, { 44, 0 })
vim.fn.winrestview({ topline = 40, skipcol = vim.api.nvim_win_get_width(src) })
check("smoothscroll left part of the top line scrolled away", vim.fn.winsaveview().skipcol > 0, vim.fn.winsaveview())
agree("smoothscroll", { b_line = 41, end_line = 45 }, 44)
agree("smoothscroll, circuit on the top line", { b_line = 39, end_line = 41 }, 41)
vim.wo[src].smoothscroll = false

print(("%d/%d checks passed"):format(pass, pass + fail))
if fail > 0 then
  os.exit(1)
end
