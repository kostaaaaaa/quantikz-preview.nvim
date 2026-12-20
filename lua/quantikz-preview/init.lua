-- quantikz-preview: live preview, checks and export for quantikz circuits.
-- parser.lua reads the circuits, quantikz-render (src/, in Rust) draws them
-- (no TeX run), and float.lua with kitty.lua puts the picture on screen.

local M = {}

local quantikz = require("quantikz-preview.parser")
local server = require("quantikz-preview.server")
local preview = require("quantikz-preview.float")
local kitty = require("quantikz-preview.kitty")

M.config = {
  binary = nil, -- the renderer to run; nil: the one :Quantikz build installed
  scale = 1.0, -- 1.0 makes gate labels about as tall as your text
  max_height = 0.45, -- of the window's height, at most
  -- ms after a keystroke before redrawing / re-checking
  debounce = 25,
  lint_debounce = 120,
  diagnostics = true,
  preview = true,
  hide_snacks_math = true, -- keep snacks.nvim's equation float quiet inside circuits
  -- :Quantikz export
  export = {
    format = "svg", -- for a path without an extension: "svg", "pdf" or "png"
    scale = 1.0, -- 1.0 makes gate labels about 12 pt tall
    density = 3, -- PNG only: pixels per point
    fg = "#000000",
    background = nil, -- nil: transparent; or a colour such as "#ffffff"
  },
}

M.ns = vim.api.nvim_create_namespace("quantikz-preview")

local cache = {} -- buf -> { tick, results, macros }
local label_diags = {} -- buf -> { [env start line] = diagnostics from the renderer }
local written = {} -- png paths in the order they were made
local timers = {} -- buf -> { update = uv_timer, lint = uv_timer }
local want ---@type {buf: integer, env: integer}?
local gen, shown_gen, frame = 0, 0, 0
local requested_key, shown_key ---@type string?, string?
local warned_error = false

-- ------------------------------------------------------------------ parsing

function M.parsed(buf)
  local tick = vim.api.nvim_buf_get_changedtick(buf)
  local c = cache[buf]
  if c and c.tick == tick then
    return c
  end
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local results, macros = quantikz.parse_buffer(lines)
  c = { tick = tick, results = results, macros = macros }
  cache[buf] = c
  return c
end

--- The circuit at 0-based line `lnum`, and its number in the file.
local function env_at(c, lnum)
  for i, res in ipairs(c.results) do
    if lnum >= res.env.b_line and lnum <= res.env.end_line then
      return res, i
    end
  end
end

-- ------------------------------------------------------------------ diagnostics

function M.lint(buf)
  if not vim.api.nvim_buf_is_valid(buf) then
    return
  end
  if not M.config.diagnostics then
    vim.diagnostic.reset(M.ns, buf)
    return
  end
  local c = M.parsed(buf)
  local out = {}
  for _, res in ipairs(c.results) do
    for _, d in ipairs(res.diags) do
      out[#out + 1] = {
        lnum = d.lnum,
        col = d.col,
        end_lnum = d.end_lnum,
        end_col = d.end_col,
        severity = d.severity,
        message = d.message,
        source = "quantikz",
      }
    end
    for _, d in ipairs((label_diags[buf] or {})[res.env.b_line] or {}) do
      out[#out + 1] = d
    end
  end
  vim.diagnostic.set(M.ns, buf, out)
end

-- ------------------------------------------------------------------ preview

--- Close the float and forget the last frame, so coming back redraws.
local function close_preview()
  want, requested_key, shown_key = nil, nil, nil
  preview.close()
end

local function hex(group, attr)
  local ok, hl = pcall(vim.api.nvim_get_hl, 0, { name = group, link = false })
  local v = ok and hl[attr or "fg"]
  return v and ("#%06x"):format(v) or nil
end

local function colors()
  return {
    fg = hex("SnacksImageMath") or hex("NormalFloat") or hex("Normal"),
    err = hex("DiagnosticError"),
    warn = hex("DiagnosticWarn"),
    accent = hex("DiagnosticInfo") or hex("Special"),
    muted = hex("Comment"),
  }
end

--- The circuit's first and last rows on screen, and the cursor's (1 = the
--- window's top), counting wrapped lines, folds and virtual lines as shown.
--- Rows outside the window fall below 1 or past its height.
local function screen_view(win, env)
  local function height(opts)
    if opts.end_row < opts.start_row then
      return { all = 0, fill = 0 }
    end
    return vim.api.nvim_win_text_height(win, opts)
  end
  local v = vim.api.nvim_win_call(win, vim.fn.winsaveview)
  local top, skip, topfill = v.topline - 1, v.skipcol or 0, v.topfill or 0
  -- A start_vcol leaves out the filler lines above start_row (topfill counts
  -- the ones shown) and the part of the top line 'smoothscroll' hid.
  local function text_row(r)
    if r < top then
      return 1 - height({ start_row = r, end_row = top - 1 }).all
    end
    local above = height({ start_row = top, end_row = r - 1, start_vcol = skip }).all
    return 1 + topfill + above + (r > top and height({ start_row = r, end_row = r }).fill or 0)
  end
  local last = env.end_line
  local last_rows = height({ start_row = last, end_row = last, start_vcol = last == top and skip or 0 }).all
  return {
    cursor_row = vim.api.nvim_win_call(win, vim.fn.winline),
    env_top = text_row(env.b_line),
    env_bottom = text_row(last) + math.max(1, last_rows) - 1,
  }
end

M._screen_view = screen_view -- for tests

--- kitty reads each frame's file once, so only the last few are kept.
local function remember(path)
  written[#written + 1] = path
  if #written > 40 then
    for i = 1, 20 do
      os.remove(written[i])
    end
    written = vim.list_slice(written, 21)
  end
end

local function set_label_diags(buf, res, bad)
  label_diags[buf] = label_diags[buf] or {}
  local list = {}
  local by_id = {}
  for r = 1, res.model.nrows do
    for _, cell in pairs(res.model.cells[r]) do
      if cell.node then
        by_id[cell.node.id] = cell.node
      end
    end
  end
  for _, b in ipairs(bad or {}) do
    local node = by_id[b.id]
    if node then
      local lnum, col = res.parser:pos(node.s)
      local end_lnum, end_col = res.parser:pos(node.e + 1)
      list[#list + 1] = {
        lnum = lnum,
        col = col,
        end_lnum = end_lnum,
        end_col = end_col,
        severity = vim.diagnostic.severity.HINT,
        message = "the preview can't typeset this label (LaTeX may still be fine): " .. tostring(b.msg or ""),
        source = "quantikz",
      }
    end
  end
  local key = res.env.b_line
  local before = label_diags[buf][key]
  label_diags[buf][key] = list
  if #list > 0 or (before and #before > 0) then
    M.lint(buf)
  end
end

function M.update(buf)
  if not M.config.preview or not preview.available() then
    return
  end
  local win = vim.api.nvim_get_current_win()
  if not vim.api.nvim_buf_is_valid(buf) or vim.api.nvim_win_get_buf(win) ~= buf then
    return
  end
  local cursor = vim.api.nvim_win_get_cursor(win)
  local lnum, col = cursor[1] - 1, cursor[2]
  local c = M.parsed(buf)
  local res = env_at(c, lnum)
  if not res then
    close_preview()
    return
  end
  want = { buf = buf, env = res.env.b_line }

  local r, cc = quantikz.cell_at(res, lnum, col)
  local size = kitty.cell_size()
  local win_w, win_h = vim.api.nvim_win_get_width(win), vim.api.nvim_win_get_height(win)
  local max_rows = math.max(4, math.floor(win_h * M.config.max_height) - 2)
  local circuit = quantikz.to_render(res, c.macros)
  local opts = {
    scale = M.config.scale * size.h / 15.5,
    max_w = math.floor((win_w - 4) * size.w),
    max_h = math.floor(max_rows * size.h),
    cell = { size.w, size.h },
    focus = r and { r, cc } or vim.NIL,
    colors = colors(),
  }
  -- the cursor moved within one cell: keep the frame
  local key = vim.fn.sha256(vim.json.encode({ circuit, opts, win_w, win_h }))
  if key == requested_key and (key ~= shown_key or preview.is_open()) then
    if key == shown_key then
      preview.place(screen_view(win, res.env))
    end
    return
  end
  requested_key = key
  -- a new file per frame: never rewrite one kitty may still be reading
  frame = frame + 1
  opts.out = ("%s/%06d.png"):format(M.dir, frame)

  gen = gen + 1
  local my = gen
  local function show(path, cols, rows)
    -- drop stale frames and frames for a circuit the cursor has left
    if
      my < shown_gen
      or not want
      or want.buf ~= buf
      or want.env ~= res.env.b_line
      or vim.api.nvim_get_current_win() ~= win
    then
      if requested_key == key then
        requested_key = nil
      end
      return
    end
    shown_gen, shown_key = my, key
    -- measured now: the window may have scrolled while the frame was drawn
    local now = env_at(M.parsed(buf), vim.api.nvim_win_get_cursor(win)[1] - 1) or res
    preview.show(win, path, cols, rows, screen_view(win, now.env))
  end

  local t0 = vim.uv.hrtime()
  server.request({ circuit = circuit, opts = opts }, function(resp)
    vim.schedule(function()
      if resp.error then
        requested_key = nil
        if not warned_error then
          warned_error = true
          vim.notify("quantikz-preview: " .. resp.error .. "\n" .. (resp.trace or ""), vim.log.levels.ERROR)
        end
        return
      end
      M.last = { render_ms = resp.ms, total_ms = (vim.uv.hrtime() - t0) / 1e6, w = resp.w, h = resp.h }
      remember(resp.path)
      if vim.api.nvim_buf_is_valid(buf) then
        set_label_diags(buf, res, resp.bad)
      end
      local cols, rows = resp.cols, resp.rows
      if type(cols) ~= "number" or type(rows) ~= "number" then
        cols, rows = preview.cells(resp.w, resp.h)
      end
      show(resp.path, cols, rows)
    end)
  end)
end

-- ------------------------------------------------------------------ export

local function notify(msg, level)
  vim.notify("quantikz-preview: " .. msg, level or vim.log.levels.INFO)
end

local EXPORT_FORMATS = { svg = true, pdf = true, png = true }

--- Write the circuit under the cursor to `path` (SVG, PDF or PNG, by its
--- extension). Without a path: <file>-circuit<n>.<format> next to the file.
function M.export(path)
  local buf = vim.api.nvim_get_current_buf()
  local lnum = vim.api.nvim_win_get_cursor(0)[1] - 1
  local c = M.parsed(buf)
  local res, index = env_at(c, lnum)
  if not res then
    notify("put the cursor inside a quantikz environment", vim.log.levels.WARN)
    return
  end
  local cfg = M.config.export
  if not path or vim.trim(path) == "" then
    local name = vim.api.nvim_buf_get_name(buf)
    local stem = name ~= "" and vim.fn.fnamemodify(name, ":p:r") or (vim.fn.getcwd() .. "/circuit")
    path = ("%s-circuit%d.%s"):format(stem, index, cfg.format)
  else
    path = vim.fn.fnamemodify(vim.fn.expand(vim.trim(path)), ":p")
    if not path:match("%.%w+$") then
      path = path .. "." .. cfg.format
    end
  end
  local ext = path:match("%.(%w+)$"):lower()
  if not EXPORT_FORMATS[ext] then
    notify(("can't export .%s: use .svg, .pdf or .png"):format(ext), vim.log.levels.WARN)
    return
  end
  if vim.fn.isdirectory(vim.fn.fnamemodify(path, ":h")) == 0 then
    notify("no such folder: " .. vim.fn.fnamemodify(path, ":h"), vim.log.levels.ERROR)
    return
  end
  local errors = #vim.tbl_filter(function(d)
    return d.severity == vim.diagnostic.severity.ERROR
  end, res.diags)
  local queued = server.request({
    cmd = "export",
    circuit = quantikz.to_render(res, c.macros),
    opts = {
      out = path,
      scale = cfg.scale,
      density = cfg.density,
      colors = { fg = cfg.fg },
      background = cfg.background or vim.NIL,
    },
  }, function(resp)
    vim.schedule(function()
      if resp.error then
        notify("export failed: " .. resp.error, vim.log.levels.ERROR)
        return
      end
      local msg = "wrote " .. vim.fn.fnamemodify(resp.path, ":~:.")
      if errors > 0 then
        msg = msg .. (" (the circuit has %d error%s)"):format(errors, errors == 1 and "" or "s")
      end
      notify(msg, errors > 0 and vim.log.levels.WARN or nil)
    end)
  end, true)
  if not queued then
    notify("the renderer isn't running; see :Quantikz status", vim.log.levels.ERROR)
  end
end

--- Install the renderer again (download or cargo build), without blocking.
function M.build()
  local build = require("quantikz-preview.build")
  local co = coroutine.create(function()
    return build.run(server.root, function(msg)
      notify(msg)
    end)
  end)
  local timer = assert(vim.uv.new_timer())
  timer:start(
    0,
    50,
    vim.schedule_wrap(function()
      if coroutine.status(co) ~= "suspended" then
        return
      end
      local ok, done, msg = coroutine.resume(co)
      if coroutine.status(co) ~= "dead" then
        return
      end
      timer:stop()
      timer:close()
      if not ok then
        notify("build failed: " .. tostring(done), vim.log.levels.ERROR)
      elseif done then
        server.stop() -- the next redraw starts the new renderer
        notify(msg)
      else
        notify(msg, vim.log.levels.ERROR)
      end
    end)
  )
end

-- ------------------------------------------------------------------ wiring

local function debounced(buf, which, ms, fn)
  timers[buf] = timers[buf] or {}
  local t = timers[buf][which]
  if not t then
    t = vim.uv.new_timer()
    timers[buf][which] = t
  end
  t:stop()
  t:start(ms, 0, function()
    vim.schedule(function()
      if vim.api.nvim_buf_is_valid(buf) then
        fn(buf)
      end
    end)
  end)
end

--- snacks.nvim previews every $...$ under the cursor in a float of its own,
--- which inside a circuit would be a second float. Answer "no equation" from
--- its doc.at_cursor there.
local function hide_snacks_math()
  if not M.config.hide_snacks_math or type(_G.Snacks) ~= "table" then
    return
  end
  local ok, doc = pcall(require, "snacks.image.doc")
  if not ok or type(doc) ~= "table" or type(doc.at_cursor) ~= "function" or doc.quantikz_preview_at_cursor then
    return
  end
  local orig = doc.at_cursor
  doc.quantikz_preview_at_cursor = orig
  doc.at_cursor = function(cb, ...)
    local buf = vim.api.nvim_get_current_buf()
    if M.config.hide_snacks_math and M.config.preview and vim.b[buf].quantikz_preview_attached and preview.available() then
      local hit, inside = pcall(function()
        return env_at(M.parsed(buf), vim.api.nvim_win_get_cursor(0)[1] - 1) ~= nil
      end)
      if hit and inside then
        return cb()
      end
    end
    return orig(cb, ...)
  end
end

function M.attach(buf)
  buf = (buf == nil or buf == 0) and vim.api.nvim_get_current_buf() or buf
  hide_snacks_math()
  if vim.b[buf].quantikz_preview_attached then
    return
  end
  vim.b[buf].quantikz_preview_attached = true
  local group = vim.api.nvim_create_augroup("quantikz-preview.buf." .. buf, { clear = true })
  local cfg = M.config

  vim.api.nvim_create_autocmd({ "TextChanged", "TextChangedI" }, {
    group = group,
    buffer = buf,
    callback = function()
      debounced(buf, "lint", cfg.lint_debounce, M.lint)
      debounced(buf, "update", cfg.debounce, M.update)
    end,
  })
  vim.api.nvim_create_autocmd({ "CursorMoved", "CursorMovedI" }, {
    group = group,
    buffer = buf,
    callback = function()
      debounced(buf, "update", cfg.debounce, M.update)
    end,
  })
  vim.api.nvim_create_autocmd({ "InsertLeave", "BufEnter" }, {
    group = group,
    buffer = buf,
    callback = function()
      M.lint(buf)
    end,
  })
  vim.api.nvim_create_autocmd({ "BufLeave", "WinLeave" }, {
    group = group,
    buffer = buf,
    callback = close_preview,
  })
  vim.api.nvim_create_autocmd("BufWipeout", {
    group = group,
    buffer = buf,
    callback = function()
      cache[buf], label_diags[buf] = nil, nil
      for _, t in pairs(timers[buf] or {}) do
        t:stop()
        t:close()
      end
      timers[buf] = nil
    end,
  })

  local c = M.parsed(buf)
  M.lint(buf)
  -- start the renderer early so the first preview does not wait for it
  if #c.results > 0 and cfg.preview and preview.available() then
    server.start()
  end
end

-- ------------------------------------------------------------------ commands

local function command(args)
  local sub, val = args.fargs[1], args.fargs[2]
  local function flag(cur)
    if val == "on" then
      return true
    elseif val == "off" then
      return false
    end
    return not cur
  end
  if sub == "preview" then
    M.config.preview = flag(M.config.preview)
    if not M.config.preview then
      close_preview()
    else
      M.update(vim.api.nvim_get_current_buf())
    end
    vim.notify("quantikz-preview: preview " .. (M.config.preview and "on" or "off"))
  elseif sub == "diagnostics" then
    M.config.diagnostics = flag(M.config.diagnostics)
    for b in pairs(cache) do
      M.lint(b)
    end
    vim.notify("quantikz-preview: diagnostics " .. (M.config.diagnostics and "on" or "off"))
  elseif sub == "export" then
    M.export(args.args:match("^%s*%S+%s+(.-)%s*$"))
  elseif sub == "build" then
    M.build()
  elseif sub == "restart" then
    close_preview()
    server.stop()
    server.start()
  elseif sub == "status" or sub == nil then
    local st = server.status()
    local lines = {
      ("renderer: %s%s"):format(
        st.running and (st.ready and "ready" or "starting") or "stopped",
        st.startup_ms and (" (started in %d ms)"):format(st.startup_ms) or ""
      ),
      ("binary: %s%s"):format(st.binary, st.version and (" (" .. st.version .. ")") or ""),
      "images: " .. M.dir,
    }
    if M.last then
      lines[#lines + 1] = ("last redraw: %.1f ms in the renderer, %.1f ms end to end, %dx%d px"):format(
        M.last.render_ms,
        M.last.total_ms,
        M.last.w,
        M.last.h
      )
    end
    if not preview.available() then
      lines[#lines + 1] = "preview off: it needs a terminal with the kitty graphics protocol (kitty, Ghostty)"
    end
    if #st.stderr > 0 then
      lines[#lines + 1] = "renderer stderr:\n" .. table.concat(st.stderr, "\n")
    end
    vim.notify(table.concat(lines, "\n"))
  else
    vim.notify("quantikz-preview: unknown subcommand " .. sub, vim.log.levels.WARN)
  end
end

function M.setup(opts)
  M.config = vim.tbl_deep_extend("force", M.config, opts or {})
  server.binary = M.config.binary

  local base = vim.env.XDG_RUNTIME_DIR
  if not base or vim.fn.isdirectory(base) == 0 then
    base = vim.fn.stdpath("cache")
  end
  M.dir = base .. "/quantikz-preview-" .. vim.fn.getpid()
  vim.fn.mkdir(M.dir, "p")

  local group = vim.api.nvim_create_augroup("quantikz-preview", { clear = true })
  vim.api.nvim_create_autocmd("FileType", {
    group = group,
    pattern = { "tex", "plaintex", "latex" },
    callback = function(ev)
      M.attach(ev.buf)
    end,
  })
  vim.api.nvim_create_autocmd({ "VimResized", "WinResized" }, {
    group = group,
    callback = function(ev)
      if ev.event == "VimResized" then
        kitty.reset_cell_size() -- the font size may have changed
      end
      if not preview.is_open() then
        return
      end
      -- the preview resizing itself also fires WinResized: ignore that
      if ev.event == "WinResized" then
        local others = vim.tbl_filter(function(w)
          return w ~= preview.win()
        end, (vim.v.event or {}).windows or {})
        if #others == 0 then
          return
        end
      end
      close_preview()
      M.update(vim.api.nvim_get_current_buf())
    end,
  })
  -- a scroll redraws nothing; the float only changes sides if it must
  vim.api.nvim_create_autocmd("WinScrolled", {
    group = group,
    callback = function()
      local win = preview.src_win()
      if not win or not vim.api.nvim_win_is_valid(win) or not (vim.v.event or {})[tostring(win)] then
        return
      end
      local buf = vim.api.nvim_win_get_buf(win)
      local res = env_at(M.parsed(buf), vim.api.nvim_win_get_cursor(win)[1] - 1)
      if res then
        preview.place(screen_view(win, res.env))
      end
    end,
  })
  vim.api.nvim_create_autocmd("ColorScheme", {
    group = group,
    callback = function()
      preview.refresh_hl()
      if preview.is_open() then
        requested_key = nil -- redraw in the new colours
        M.update(vim.api.nvim_get_current_buf())
      end
    end,
  })
  vim.api.nvim_create_autocmd("VimLeavePre", {
    group = group,
    callback = function()
      preview.close() -- also frees the images in kitty
      server.stop()
      vim.fn.delete(M.dir, "rf")
    end,
  })
  vim.api.nvim_create_user_command("Quantikz", command, {
    nargs = "*",
    desc = "quantikz-preview: quantikz preview and checks",
    complete = function(arglead, line)
      local words = vim.split(line, "%s+")
      if #words > 2 and words[2] == "export" then
        return vim.fn.getcompletion(arglead, "file")
      end
      local opts
      if #words <= 2 then
        opts = { "preview", "diagnostics", "export", "status", "restart", "build" }
      elseif words[2] == "preview" or words[2] == "diagnostics" then
        opts = { "on", "off", "toggle" }
      else
        opts = {}
      end
      return vim.tbl_filter(function(o)
        return o:find(arglead, 1, true) == 1
      end, opts)
    end,
  })

  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(b) and vim.tbl_contains({ "tex", "plaintex", "latex" }, vim.bo[b].filetype) then
      M.attach(b)
    end
  end
end

return M
