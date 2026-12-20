-- The floating window that shows the rendered circuit (see kitty.lua).
--
-- Frames alternate between two image ids: a new frame is sent under the id
-- not on screen, then the placeholders switch to it in one redraw, so the float
-- never shows an empty or half-drawn frame.

local kitty = require("quantikz-preview.kitty")

local M = {}

local ns = vim.api.nvim_create_namespace("quantikz-preview.float")

local state = {
  win = nil, ---@type integer?
  buf = nil, ---@type integer?
  src_win = nil, ---@type integer?
  anchor = nil, ---@type "top"|"bottom"|nil
  w = nil, ---@type integer? size in cells, without the border
  h = nil, ---@type integer?
  ids = nil, ---@type integer[]? the two image ids in use
  slot = 0, -- which of `ids` is on screen; 0 when nothing is
  sent = {}, ---@type table<integer, boolean> ids with image data in kitty
}

function M.available()
  return kitty.supported()
end

local function buf()
  if state.buf and vim.api.nvim_buf_is_valid(state.buf) then
    return state.buf
  end
  state.buf = vim.api.nvim_create_buf(false, true)
  vim.bo[state.buf].bufhidden = "hide"
  vim.bo[state.buf].undolevels = -1
  vim.bo[state.buf].filetype = "quantikz_preview"
  return state.buf
end

--- Image size in terminal cells.
function M.cells(px_w, px_h)
  local c = kitty.cell_size()
  return math.max(1, math.ceil(px_w / c.w - 0.01)), math.max(1, math.ceil(px_h / c.h - 0.01))
end

local function free_all()
  for id in pairs(state.sent) do
    kitty.delete(id)
  end
  state.sent, state.slot = {}, 0
end

--- The edge the float goes on: away from the circuit, and where it already is
--- unless the circuit would run under it. `view` has the circuit's first and
--- last screen rows and the cursor's (1 = the window's top). The float takes
--- h + 2 rows with its border.
---@return "top"|"bottom"
function M.pick_side(current, view, win_h, h)
  local function hits(side, first, last)
    if side == "top" then
      return first <= h + 2 and last >= 1
    end
    return last >= win_h - h - 1 and first <= win_h
  end
  local function clear(side)
    return not hits(side, view.env_top, view.env_bottom)
  end
  if current and clear(current) then
    return current
  end
  local room_above, room_below = view.env_top - 1, win_h - view.env_bottom
  local side = room_below >= room_above and "bottom" or "top"
  if clear(side) then
    return side
  end
  -- The float covers part of the circuit either way: keep it off the cursor.
  local row = view.cursor_row
  if current and not hits(current, row, row) then
    return current
  end
  return row > win_h / 2 and "top" or "bottom"
end

local function win_config(src_win, side, w, h)
  local win_w = vim.api.nvim_win_get_width(src_win)
  local win_h = vim.api.nvim_win_get_height(src_win)
  return {
    relative = "win",
    win = src_win,
    row = side == "top" and 0 or math.max(0, win_h - h - 2),
    col = math.max(0, math.floor((win_w - w - 2) / 2)),
    width = w,
    height = h,
    style = "minimal",
    border = "rounded",
    focusable = false,
    zindex = 45,
  }
end

--- Show `path`, a PNG of exactly cols x rows cells, over `src_win`.
function M.show(src_win, path, cols, rows, view)
  if not M.available() or not vim.api.nvim_win_is_valid(src_win) then
    return
  end
  local win_w = vim.api.nvim_win_get_width(src_win)
  local win_h = vim.api.nvim_win_get_height(src_win)
  local w = math.max(1, math.min(cols, win_w - 2, kitty.MAX_CELLS))
  local h = math.max(1, math.min(rows, win_h - 2, kitty.MAX_CELLS))
  local current = (state.src_win == src_win) and state.anchor or nil
  local anchor = M.pick_side(current, view, win_h, h)

  local ids = kitty.ids()
  if state.ids and state.ids[1] ~= ids[1] then
    free_all() -- 'termguicolors' changed, and with it the ids
  end
  state.ids = ids
  local slot = state.slot == 1 and 2 or 1
  local id = ids[slot]
  if not kitty.show(id, path, w, h) then
    return
  end
  state.sent[id] = true

  local b = buf()
  local lines = kitty.lines(id, w, h)
  vim.bo[b].modifiable = true
  vim.api.nvim_buf_set_lines(b, 0, -1, false, lines)
  vim.bo[b].modifiable = false
  vim.api.nvim_buf_clear_namespace(b, ns, 0, -1)
  vim.api.nvim_buf_set_extmark(b, ns, 0, 0, {
    end_row = h - 1,
    end_col = #lines[h],
    hl_group = kitty.hl(id),
    priority = 1000,
  })
  state.slot = slot

  local cfg = win_config(src_win, anchor, w, h)
  if state.win and vim.api.nvim_win_is_valid(state.win) then
    vim.api.nvim_win_set_config(state.win, cfg)
  else
    cfg.noautocmd = true
    state.win = vim.api.nvim_open_win(b, false, cfg)
    vim.wo[state.win].winblend = 0
    vim.wo[state.win].wrap = false
  end
  vim.api.nvim_win_set_cursor(state.win, { 1, 0 })
  state.src_win, state.anchor, state.w, state.h = src_win, anchor, w, h
end

--- Move the float if the circuit now runs under it, without redrawing.
function M.place(view)
  if not M.is_open() or not vim.api.nvim_win_is_valid(state.src_win) then
    return
  end
  local win_h = vim.api.nvim_win_get_height(state.src_win)
  local side = M.pick_side(state.anchor, view, win_h, state.h)
  if side ~= state.anchor then
    vim.api.nvim_win_set_config(state.win, win_config(state.src_win, side, state.w, state.h))
    state.anchor = side
  end
end

function M.src_win()
  return M.is_open() and state.src_win or nil
end

--- A colour scheme change clears the highlight that names the image.
function M.refresh_hl()
  if state.slot > 0 and state.ids then
    kitty.hl(state.ids[state.slot])
  end
end

function M.close()
  if state.win and vim.api.nvim_win_is_valid(state.win) then
    pcall(vim.api.nvim_win_close, state.win, true)
  end
  free_all()
  state.win, state.src_win, state.anchor, state.w, state.h = nil, nil, nil, nil, nil
end

function M.win()
  return state.win
end

function M.is_open()
  return state.win ~= nil and vim.api.nvim_win_is_valid(state.win)
end

return M
