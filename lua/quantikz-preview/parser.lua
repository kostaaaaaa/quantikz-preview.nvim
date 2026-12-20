-- Reads quantikz environments out of a LaTeX buffer: splits each into rows
-- (\\) and cells (&), reads each cell's commands, builds the model the renderer
-- draws, and checks it for the mistakes LaTeX lets through or reports badly.
--
-- lnum/col are 0-based like vim.diagnostic; rows and cells are 1-based like
-- quantikz (the \lstick column is column 1).

local macros_mod = require("quantikz-preview.macros")

local M = {}

local SEV = vim.diagnostic.severity

-- Argument spec per command: "o" = optional [...], "m" = mandatory {...}.
-- kind: node        draws something in its cell
--       mod         changes wires or adds a decoration
--       ignore      draws nothing (spacing, aliases)
--       unsupported valid quantikz that the preview only draws as a placeholder
M.commands = {
  gate = { args = "ooom", kind = "node" },
  ctrl = { args = "om", kind = "node" },
  octrl = { args = "om", kind = "node" },
  control = { args = "om", kind = "node" },
  ocontrol = { args = "om", kind = "node" },
  targ = { args = "om", kind = "node" },
  targX = { args = "om", kind = "node" },
  swap = { args = "om", kind = "node" },
  phase = { args = "om", kind = "node" },
  meter = { args = "ooom", kind = "node" },
  metercw = { args = "ooom", kind = "node" },
  meterD = { args = "om", kind = "node" },
  measure = { args = "om", kind = "node" },
  measuretab = { args = "om", kind = "node" },
  trash = { args = "om", kind = "node" },
  ground = { args = "om", kind = "node" },
  lstick = { args = "om", kind = "node" },
  rstick = { args = "om", kind = "node" },
  midstick = { args = "om", kind = "node" },
  push = { args = "m", kind = "node" },
  qw = { args = "", kind = "mod" },
  cw = { args = "", kind = "mod" },
  qwbundle = { args = "om", kind = "mod" },
  vqw = { args = "m", kind = "mod" },
  vcw = { args = "m", kind = "mod" },
  cwbend = { args = "m", kind = "mod" },
  wire = { args = "ooom", kind = "mod" },
  setwiretype = { args = "om", kind = "mod" },
  wireoverride = { args = "oom", kind = "mod" },
  slice = { args = "om", kind = "mod" },
  gategroup = { args = "om", kind = "mod" },
  ghost = { args = "oom", kind = "ignore" },
  gateinput = { args = "om", kind = "ignore" },
  gateoutput = { args = "om", kind = "ignore" },
  alias = { args = "m", kind = "ignore" },
  linethrough = { args = "", kind = "ignore" },
  phantomgate = { args = "m", kind = "ignore" },
  hphantomgate = { args = "m", kind = "ignore" },
  permute = { args = "m", kind = "unsupported" },
  wave = { args = "o", kind = "unsupported" },
  sliceallr = { args = "", kind = "unsupported" },
  sliceallvr = { args = "", kind = "unsupported" },
  makeebit = { args = "om", kind = "unsupported" },
  ctrlbundle = { args = "oom", kind = "unsupported" },
  inputD = { args = "om", kind = "unsupported" },
  bin = { args = "om", kind = "unsupported" },
}

-- Fine as plain cell content (cells are in math mode), so not flagged.
local TEXT_CMDS = {}
for name in
  ([[ldots cdots vdots ddots dots quad qquad hspace hfill vphantom phantom hphantom
  ket bra braket ketbra proj ensuremath text textrm textit textbf mathrm mathit mathbf
  mathcal mathbb mathsf frac tfrac dfrac sqrt cdot otimes oplus dagger dag pm mp times
  alpha beta gamma delta epsilon varepsilon zeta eta theta vartheta iota kappa lambda mu
  nu xi pi varpi rho varrho sigma varsigma tau upsilon phi varphi chi psi omega Gamma
  Delta Theta Lambda Xi Pi Sigma Upsilon Phi Psi Omega langle rangle left right big Big
  overline hat tilde bar vec operatorname]]):gmatch("%S+")
do
  TEXT_CMDS[name] = true
end

-- Labels that LaTeX typesets in math mode (tikz-cd cells) vs text mode (node labels).
local MATH_LABEL = { gate = true, text = true, measure = true, measuretab = true, meterD = true, unknown = true }

-- ------------------------------------------------------------------ helpers

local function trim(s)
  return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

--- Cut a `%` comment off a line (keeping `\%`), replacing it with spaces so
--- that every column still lines up with the buffer.
local function strip_comment(line)
  local i, n = 1, #line
  while i <= n do
    local ch = line:sub(i, i)
    if ch == "\\" then
      i = i + 2
    elseif ch == "%" then
      return line:sub(1, i - 1) .. string.rep(" ", n - i + 1)
    else
      i = i + 1
    end
  end
  return line
end
M.strip_comment = strip_comment

--- text:sub(i, i) is `open`; return the inside and the index after the close.
local function read_balanced(text, i, open, close)
  local depth, j, n = 0, i, #text
  while j <= n do
    local ch = text:sub(j, j)
    if ch == "\\" then
      j = j + 2
    else
      if ch == open then
        depth = depth + 1
      elseif ch == close then
        depth = depth - 1
        if depth == 0 then
          return text:sub(i + 1, j - 1), j + 1
        end
      end
      j = j + 1
    end
  end
  return nil, n + 1
end
M.read_balanced = read_balanced

--- text:sub(i, i) is `[`; braces may hide a `]`, as in [label={[red]x}].
local function read_bracket(text, i)
  local depth, j, n = 0, i + 1, #text
  while j <= n do
    local ch = text:sub(j, j)
    if ch == "\\" then
      j = j + 2
    else
      if ch == "{" then
        depth = depth + 1
      elseif ch == "}" then
        depth = depth - 1
      elseif ch == "]" and depth == 0 then
        return text:sub(i + 1, j - 1), j + 1
      end
      j = j + 1
    end
  end
  return nil, n + 1
end
M.read_bracket = read_bracket

local function skip_ws(text, i)
  return text:find("[^%s]", i) or (#text + 1)
end

--- A mandatory argument the way TeX reads it: a {group}, or else one token.
--- Returns arg, next index; arg is nil when there is nothing to take.
local function read_mandatory(text, i)
  local j = skip_ws(text, i)
  local ch = text:sub(j, j)
  if ch == "{" then
    return read_balanced(text, j, "{", "}")
  elseif ch == "\\" then
    local name = text:match("^\\%a+", j) or text:sub(j, j + 1)
    return name, j + #name
  elseif ch ~= "" and not ch:match("[}&%]]") then
    return ch, j + 1
  end
  return nil, i
end

--- Split `a, b={c,d}, 2` at top-level commas.
local function split_opts(s)
  local out, depth, start = {}, 0, 1
  for i = 1, #s do
    local ch = s:sub(i, i)
    if ch == "{" then
      depth = depth + 1
    elseif ch == "}" then
      depth = depth - 1
    elseif ch == "," and depth == 0 then
      out[#out + 1] = trim(s:sub(start, i - 1))
      start = i + 1
    end
  end
  out[#out + 1] = trim(s:sub(start))
  return out
end

--- Options of \gate, \lstick, \gategroup, \ctrl...: a bare number is `wires`.
local function parse_opts(s)
  local o = { keys = {} }
  if not s or s == "" then
    return o
  end
  for _, part in ipairs(split_opts(s)) do
    local k, v = part:match("^([^=]-)%s*=%s*(.*)$")
    if k then
      v = v:gsub("^{(.*)}$", "%1")
      o.keys[trim(k)] = v
    elseif tonumber(part) then
      o.wires = tonumber(part)
    elseif part ~= "" then
      o.keys[part] = true
    end
  end
  o.wires = o.wires or tonumber(o.keys.wires or "")
  o.steps = tonumber(o.keys.steps or "")
  return o
end
M.parse_opts = parse_opts

--- Optimal-string-alignment distance, for "did you mean \gate?".
local function osa(a, b)
  local la, lb = #a, #b
  if math.abs(la - lb) > 2 then
    return 3
  end
  local d = {}
  for i = 0, la do
    d[i] = { [0] = i }
  end
  for j = 0, lb do
    d[0][j] = j
  end
  for i = 1, la do
    for j = 1, lb do
      local cost = a:sub(i, i) == b:sub(j, j) and 0 or 1
      d[i][j] = math.min(d[i - 1][j] + 1, d[i][j - 1] + 1, d[i - 1][j - 1] + cost)
      if i > 1 and j > 1 and a:sub(i, i) == b:sub(j - 1, j - 1) and a:sub(i - 1, i - 1) == b:sub(j, j) then
        d[i][j] = math.min(d[i][j], d[i - 2][j - 2] + 1)
      end
    end
  end
  return d[la][lb]
end

local function suggest(name)
  local best, best_d
  for cand in pairs(M.commands) do
    local dist = osa(name:lower(), cand:lower())
    if dist < (best_d or 99) or (dist == best_d and cand < best) then
      best, best_d = cand, dist
    end
  end
  local limit = #name <= 4 and 1 or 2
  if best_d and best_d <= limit then
    return best
  end
end
M.suggest = suggest

-- ------------------------------------------------------------ environments

--- Find every quantikz environment. Returns a list of
--- { s_line, s_col, e_line, e_col, unterminated } (0-based): the body runs from
--- just after \begin{quantikz} to just before \end{quantikz}.
function M.find_envs(lines)
  local envs, open = {}, nil
  for l, raw in ipairs(lines) do
    local line = strip_comment(raw)
    local pos = 1
    while true do
      if not open then
        local s, e = line:find("\\begin%s*{quantikz}", pos)
        if not s then
          break
        end
        open = { s_line = l - 1, s_col = e, b_line = l - 1, b_col = s - 1 }
        pos = e + 1
      else
        local s, e = line:find("\\end%s*{quantikz}", pos)
        if not s then
          break
        end
        open.e_line, open.e_col, open.end_line, open.end_col = l - 1, s - 1, l - 1, e
        envs[#envs + 1] = open
        open = nil
        pos = e + 1
      end
    end
  end
  if open then
    open.e_line, open.e_col = #lines - 1, #(lines[#lines] or "")
    open.end_line, open.end_col = open.e_line, open.e_col
    open.unterminated = true
    envs[#envs + 1] = open
  end
  return envs
end

-- --------------------------------------------------------------- parsing

local Parser = {}
Parser.__index = Parser

--- Build the text of one environment body (comments blanked out) with a map
--- from offsets back to buffer positions.
local function body_of(lines, env)
  local parts, starts = {}, {}
  local off = 1
  for l = env.s_line, env.e_line do
    local line = strip_comment(lines[l + 1] or "")
    local from = (l == env.s_line) and env.s_col or 0
    local to = (l == env.e_line) and env.e_col or #line
    local piece = line:sub(from + 1, to)
    starts[#starts + 1] = { off = off, line = l, col = from }
    parts[#parts + 1] = piece
    off = off + #piece + 1
  end
  return table.concat(parts, "\n"), starts
end

function Parser.new(lines, env, macros)
  local self = setmetatable({}, Parser)
  self.env = env
  self.text, self.starts = body_of(lines, env)
  self.macros = macros or {}
  self.diags = {}
  return self
end

--- Offset in the body -> 0-based buffer line, col.
function Parser:pos(off)
  local starts = self.starts
  local lo, hi = 1, #starts
  while lo < hi do
    local mid = math.floor((lo + hi + 1) / 2)
    if starts[mid].off <= off then
      lo = mid
    else
      hi = mid - 1
    end
  end
  local st = starts[lo]
  return st.line, st.col + math.max(0, off - st.off)
end

function Parser:diag(s, e, sev, msg, r, c)
  local lnum, col = self:pos(s)
  local end_lnum, end_col = self:pos(math.max(s, e) + 1)
  self.diags[#self.diags + 1] = {
    lnum = lnum,
    col = col,
    end_lnum = end_lnum,
    end_col = end_col,
    severity = sev,
    message = msg,
    r = r,
    c = c,
  }
end

--- Split the body into rows of cells, at top-level `\\` and `&`.
function Parser:split()
  local text = self.text
  local rows, row = {}, {}
  local cell_start = 1
  local stack = {}
  local i, n = 1, #text

  -- Skip an optional [..] (environment options, or `\\[2pt]` row spacing).
  local function skip_options(j)
    local k = skip_ws(text, j)
    if text:sub(k, k) == "[" then
      local _, after = read_bracket(text, k)
      return after
    end
    return j
  end

  i = skip_options(1)
  cell_start = i
  while i <= n do
    local ch = text:sub(i, i)
    if ch == "\\" then
      if text:sub(i + 1, i + 1) == "\\" and #stack == 0 then
        row[#row + 1] = { s = cell_start, e = i - 1 }
        row.br = i
        rows[#rows + 1] = row
        row = {}
        i = skip_options(i + 2)
        if text:sub(i, i) == "*" then
          i = i + 1
        end
        cell_start = i
      else
        i = i + 2
      end
    elseif ch == "{" then
      stack[#stack + 1] = i
      i = i + 1
    elseif ch == "}" then
      if #stack == 0 then
        self:diag(i, i, SEV.ERROR, "this } has no matching {")
      else
        stack[#stack] = nil
      end
      i = i + 1
    elseif ch == "&" and #stack == 0 then
      row[#row + 1] = { s = cell_start, e = i - 1 }
      cell_start = i + 1
      i = i + 1
    else
      i = i + 1
    end
  end
  for _, open in ipairs(stack) do
    self:diag(open, open, SEV.ERROR, "this { is never closed")
  end
  row[#row + 1] = { s = cell_start, e = n }
  rows[#rows + 1] = row
  -- A trailing `\\` leaves an empty last row; LaTeX ignores it, so do we.
  local last = rows[#rows]
  if #last == 1 and not text:sub(last[1].s, last[1].e):find("%S") then
    rows[#rows] = nil
  end
  return rows
end

--- Read the commands in one cell. `base` is the offset of text[1] in the
--- body; `force` = {s, e} pins every item to one range (macro expansions).
function Parser:items(text, base, force, depth)
  local items = {}
  local i, n = 1, #text
  local function range(s, e)
    if force then
      return force[1], force[2]
    end
    return base + s - 1, base + e - 1
  end
  local function add_text(raw, s, e)
    local last = items[#items]
    local rs, re = range(s, e)
    if last and last.type == "text" then
      last.raw = last.raw .. raw
      last.e = re
    else
      items[#items + 1] = { type = "text", raw = raw, s = rs, e = re }
    end
  end

  while i <= n do
    local ch = text:sub(i, i)
    if ch:match("%s") then
      local last = items[#items]
      if last and last.type == "text" then
        last.raw = last.raw .. " "
      end
      i = i + 1
    elseif ch == "\\" then
      local name = text:match("^%a+", i + 1)
      if not name then
        -- control symbol: \  \, \; \{ ...
        add_text(text:sub(i, i + 1), i, i + 1)
        i = i + 2
      else
        local start = i
        i = i + 1 + #name
        local spec = M.commands[name]
        local macro = not spec and self.macros[name]
        if spec then
          local it = { type = "cmd", name = name, opts = {}, args = {}, s = 0, e = 0 }
          for a in spec.args:gmatch(".") do
            if a == "o" then
              local j = skip_ws(text, i)
              if text:sub(j, j) == "[" then
                local val, after = read_bracket(text, j)
                it.opts[#it.opts + 1] = val or ""
                i = after
              else
                it.opts[#it.opts + 1] = false
              end
            else
              local val, after = read_mandatory(text, i)
              if val == nil then
                it.missing = true
              else
                it.args[#it.args + 1] = val
                i = after
              end
            end
          end
          it.s, it.e = range(start, i - 1)
          items[#items + 1] = it
        elseif macro and (depth or 0) < 8 then
          local call_end = macros_mod.call_end(text, i, macro)
          local expanded = macros_mod.expand(text:sub(start, call_end - 1), self.macros)
          local rs, re = range(start, call_end - 1)
          for _, sub in ipairs(self:items(expanded, base, { rs, re }, (depth or 0) + 1)) do
            sub.macro = name
            items[#items + 1] = sub
          end
          i = call_end
        elseif TEXT_CMDS[name] then
          -- keep it and its {} arguments as text
          local j = i
          while text:sub(skip_ws(text, j), skip_ws(text, j)) == "{" do
            local _, after = read_balanced(text, skip_ws(text, j), "{", "}")
            j = after
          end
          add_text(text:sub(start, j - 1), start, j - 1)
          i = j
        else
          -- unknown: take the {} groups that follow, as LaTeX probably would
          local it = { type = "cmd", name = name, unknown = true, opts = {}, args = {} }
          local j = skip_ws(text, i)
          while text:sub(j, j) == "[" or text:sub(j, j) == "{" do
            if text:sub(j, j) == "[" then
              local val, after = read_bracket(text, j)
              it.opts[#it.opts + 1] = val or ""
              i = after
            else
              local val, after = read_balanced(text, j, "{", "}")
              it.args[#it.args + 1] = val or ""
              i = after
            end
            j = skip_ws(text, i)
          end
          it.s, it.e = range(start, i - 1)
          items[#items + 1] = it
        end
      end
    elseif ch == "{" then
      local inner, after = read_balanced(text, i, "{", "}")
      add_text(inner or text:sub(i + 1), i, after - 1)
      i = after
    elseif ch == "$" then
      local close = text:find("$", i + 1, true) or n
      add_text(text:sub(i, close), i, close)
      i = close + 1
    else
      local j = text:find("[%s\\{$]", i) or (n + 1)
      add_text(text:sub(i, j - 1), i, j - 1)
      i = j
    end
  end
  return items
end

-- ---------------------------------------------------------------- model

--- A short name for a row in messages: "row 3 (q_2)".
local function row_name(model, r)
  local lab = model.row_labels[r]
  if lab then
    lab = lab:gsub("\\ket%s*{(.-)}", "|%1>"):gsub("[%$\\{}]", "")
    lab = trim(lab)
    if lab ~= "" and #lab <= 12 then
      return ("row %d (%s)"):format(r, lab)
    end
  end
  return ("row %d"):format(r)
end

local function cmd_text(it)
  if it.type == "text" then
    return trim(it.raw)
  end
  local s = "\\" .. it.name
  if it.args[1] then
    s = s .. "{" .. it.args[1] .. "}"
  end
  return s
end

--- Build the circuit model from the split rows.
function Parser:build(rows)
  local model = {
    nrows = #rows,
    ncols = 0,
    rows = {},
    cells = {}, -- cells[r][c] = { s, e, node, items }
    nodes = {},
    vlines = {},
    hlines = {},
    bundles = {},
    slices = {},
    groups = {},
    overrides = {},
    row_labels = {},
    diags = self.diags,
  }
  local row_init = {} -- \setwiretype[row]{t} from an earlier row
  local next_id = 0

  local function new_node(node, it, r, c)
    next_id = next_id + 1
    node.id, node.r, node.c, node.s, node.e = next_id, r, c, it.s, it.e
    node.mode = MATH_LABEL[node.k] and "math" or "text"
    return node
  end

  for r, row in ipairs(rows) do
    model.cells[r] = {}
    local cur = row_init[r] or "q"
    local segs = { "" }
    model.ncols = math.max(model.ncols, #row)
    for c, cell in ipairs(row) do
      local items = self:items(self.text:sub(cell.s, cell.e), cell.s)
      local info = { s = cell.s, e = cell.e, items = items }
      model.cells[r][c] = info
      local seg_at_node, explicit
      local text_parts, text_s, text_e = {}, nil, nil

      local function place(node, it)
        if info.node then
          self:diag(
            it.s,
            it.e,
            SEV.ERROR,
            ("%s and %s are in the same cell; is an & missing between them?"):format(
              cmd_text(info.node_item),
              cmd_text(it)
            ),
            r,
            c
          )
          return
        end
        info.node, info.node_item = new_node(node, it, r, c), it
        seg_at_node = seg_at_node or cur
      end

      for _, it in ipairs(items) do
        if it.type == "text" then
          if it.raw:find("%S") then
            text_parts[#text_parts + 1] = it.raw
            text_s = text_s or it.s
            text_e = it.e
          end
        else
          local name, spec = it.name, M.commands[it.name]
          local o = parse_opts(it.opts[1] or "")
          local arg = it.args[1]
          if it.missing then
            self:diag(
              it.s,
              it.e,
              SEV.ERROR,
              ("\\%s needs an argument in braces: write \\%s{%s}"):format(name, name, ""),
              r,
              c
            )
            arg = arg or ""
          end
          local function vertical(kind_name)
            local n = tonumber(trim(arg or ""))
            if not n or n ~= math.floor(n) then
              self:diag(
                it.s,
                it.e,
                SEV.ERROR,
                ("\\%s expects a whole number of rows, not `%s`"):format(kind_name, arg or ""),
                r,
                c
              )
              return nil
            end
            return n
          end

          if it.unknown then
            local guess = suggest(name)
            if guess then
              self:diag(
                it.s,
                it.e,
                SEV.ERROR,
                ("unknown command \\%s; did you mean \\%s?"):format(name, guess),
                r,
                c
              )
            else
              self:diag(
                it.s,
                it.e,
                SEV.INFO,
                ("\\%s is not a quantikz command or a macro defined in this file"):format(name),
                r,
                c
              )
            end
            place({ k = "unknown", name = name, label = arg or "", severe = guess ~= nil }, it)
          elseif spec.kind == "unsupported" then
            self:diag(it.s, it.e, SEV.HINT, ("the preview does not draw \\%s"):format(name), r, c)
            place({ k = "unsupported", name = name }, it)
          elseif spec.kind == "ignore" then
            -- draws nothing
          elseif name == "gate" then
            place({ k = "gate", label = arg or "", wires = o.wires or 1 }, it)
          elseif name == "ctrl" or name == "octrl" then
            local open = name == "octrl" or o.keys.open == true
            place({ k = "ctrl", open = open }, it)
            local n = vertical(name)
            if n and n ~= 0 then
              local t = (o.keys["vertical wire"] == "c") and "c" or "q"
              model.vlines[#model.vlines + 1] = { r = r, c = c, to = r + n, t = t, src = it, from = name }
            elseif n == 0 then
              self:diag(it.s, it.e, SEV.WARN, ("\\%s{0} draws no control line"):format(name), r, c)
            end
          elseif name == "control" or name == "ocontrol" then
            place({ k = "ctrl", open = name == "ocontrol" or o.keys.open == true, lone = true }, it)
          elseif name == "targ" then
            place({ k = "targ" }, it)
          elseif name == "targX" then
            place({ k = "targX" }, it)
          elseif name == "swap" then
            place({ k = "targX" }, it)
            local n = vertical(name)
            if n and n ~= 0 then
              model.vlines[#model.vlines + 1] = { r = r, c = c, to = r + n, t = "q", src = it, from = "swap" }
            end
          elseif name == "phase" then
            place({ k = "phase", label = arg or "" }, it)
          elseif name == "meter" or name == "metercw" then
            place({ k = "meter", label = arg or "" }, it)
          elseif name == "meterD" or name == "measure" or name == "measuretab" then
            place({ k = name, label = arg or "" }, it)
          elseif name == "trash" or name == "ground" then
            place({ k = name, label = arg or "" }, it)
          elseif name == "lstick" or name == "rstick" or name == "midstick" then
            place({ k = name, label = arg or "", wires = o.wires or 1 }, it)
            if name == "lstick" then
              model.row_labels[r] = arg
            end
          elseif name == "push" then
            place({ k = "text", label = arg or "" }, it)
          elseif name == "qw" then
            -- legacy: quantikz draws wires on its own
          elseif name == "cw" then
            explicit = "c"
          elseif name == "qwbundle" then
            model.bundles[#model.bundles + 1] = { r = r, c = c, label = arg or "" }
          elseif name == "vqw" or name == "vcw" or name == "cwbend" then
            local n = vertical(name)
            if n and n ~= 0 then
              model.vlines[#model.vlines + 1] =
                { r = r, c = c, to = r + n, t = name == "vqw" and "q" or "c", src = it, from = name }
            end
          elseif name == "wire" then
            local dir = trim(it.opts[1] or "l")
            local len = tonumber(trim(it.opts[2] or "1")) or 1
            local t = trim(arg or "q")
            if dir == "u" or dir == "d" then
              local to = dir == "d" and r + len or r - len
              model.vlines[#model.vlines + 1] = { r = r, c = c, to = to, t = t, src = it, from = "wire" }
            elseif dir == "r" then
              model.hlines[#model.hlines + 1] = { r = r, c1 = c, c2 = c + len, t = t }
            else
              model.hlines[#model.hlines + 1] = { r = r, c1 = c - len, c2 = c, t = t }
            end
          elseif name == "setwiretype" then
            local t = trim(arg or "q")
            if t == "u" then
              t = "q"
            end
            local target = tonumber(trim(it.opts[1] or ""))
            if target and target > r then
              row_init[target] = t
            elseif not target or target == r then
              cur = t
            end
          elseif name == "wireoverride" then
            local tr = tonumber(trim(it.opts[1] or "")) or r
            local tc = tonumber(trim(it.opts[2] or "")) or c
            model.overrides[#model.overrides + 1] = { r = tr, c = tc, t = trim(arg or "n") }
          elseif name == "slice" then
            model.slices[#model.slices + 1] = { c = c, label = arg or "" }
          elseif name == "gategroup" then
            model.groups[#model.groups + 1] = {
              r = r,
              c = c,
              wires = o.wires or 1,
              steps = o.steps or 1,
              label = arg or "",
              src = it,
            }
          end
        end
      end

      if #text_parts > 0 then
        local raw = trim(table.concat(text_parts, " "))
        place({ k = "text", label = raw }, { type = "text", raw = raw, s = text_s, e = text_e })
      end
      if c >= 2 then
        segs[c] = explicit or seg_at_node or cur
      end
    end
    model.rows[r] = { len = #row, segs = segs, br = row.br }
  end

  for _, ov in ipairs(model.overrides) do
    local row = model.rows[ov.r]
    if row and ov.c >= 2 and ov.c <= row.len then
      row.segs[ov.c] = ov.t
    end
  end
  return model
end

-- ---------------------------------------------------------------- checks

--- The node drawn at (r, c), or the multi-row gate / stick covering it.
local function node_at(model, r, c)
  local cell = model.cells[r] and model.cells[r][c]
  if cell and cell.node then
    return cell.node, cell
  end
  local cov = model.covered[r .. ":" .. c]
  return cov, cell
end

function Parser:check(model)
  local R = model.nrows
  model.covered = {}

  -- multi-row gates and sticks
  for r = 1, R do
    for c, cell in pairs(model.cells[r]) do
      local node = cell.node
      if node and (node.wires or 1) > 1 then
        local last = r + node.wires - 1
        if last > R then
          self:diag(
            node.s,
            node.e,
            SEV.ERROR,
            ("\\%s[%d] spans rows %d-%d, but this circuit has %d rows"):format(
              node.k == "gate" and "gate" or node.k,
              node.wires,
              r,
              last,
              R
            ),
            r,
            c
          )
        end
        for rr = r + 1, math.min(last, R) do
          local other = model.cells[rr][c]
          if other and other.node then
            self:diag(
              other.node.s,
              other.node.e,
              SEV.WARN,
              ("this cell is under the \\%s[%d] from %s; it should be empty"):format(
                node.k == "gate" and "gate" or node.k,
                node.wires,
                row_name(model, r)
              ),
              rr,
              c
            )
          else
            model.covered[rr .. ":" .. c] = node
          end
        end
      end
    end
  end

  -- vertical lines: in range, and landing on something sensible
  local spans = {} -- spans[c] = list of {lo, hi}
  for _, v in ipairs(model.vlines) do
    local it = v.src
    if v.to < 1 or v.to > R then
      self:diag(
        it.s,
        it.e,
        SEV.ERROR,
        ("\\%s points to row %d, but this circuit has %d rows"):format(v.from, v.to, R),
        v.r,
        v.c
      )
      v.bad = true
    else
      spans[v.c] = spans[v.c] or {}
      table.insert(spans[v.c], { math.min(v.r, v.to), math.max(v.r, v.to) })
      local target = node_at(model, v.to, v.c)
      local where = ("%s, column %d"):format(row_name(model, v.to), v.c)
      if v.from == "ctrl" or v.from == "octrl" then
        if not target then
          self:diag(
            it.s,
            it.e,
            SEV.WARN,
            ("control line ends on an empty spot: nothing in %s"):format(where),
            v.r,
            v.c
          )
        elseif target.k == "meter" or target.k == "measure" or target.k == "meterD" or target.k == "measuretab" then
          self:diag(it.s, it.e, SEV.WARN, ("control line ends on a measurement in %s"):format(where), v.r, v.c)
        elseif target.k == "lstick" or target.k == "rstick" or target.k == "text" then
          self:diag(it.s, it.e, SEV.WARN, ("control line ends on a label in %s"):format(where), v.r, v.c)
        end
      elseif v.from == "swap" then
        if not target or target.k ~= "targX" then
          self:diag(it.s, it.e, SEV.WARN, ("\\swap expects \\targX{} in %s"):format(where), v.r, v.c)
        end
      end
    end
  end

  -- targets and lone controls must be reached by some vertical line
  local function connected(r, c)
    for _, sp in ipairs(spans[c] or {}) do
      if r >= sp[1] and r <= sp[2] then
        return true
      end
    end
    return false
  end
  for r = 1, R do
    for c, cell in pairs(model.cells[r]) do
      local node = cell.node
      if node and not connected(r, c) then
        local what = node.k == "targ" and "this target (\\targ)"
          or node.k == "targX" and "this \\targX"
          or (node.k == "ctrl" and node.lone) and ("this \\" .. (node.open and "ocontrol" or "control"))
        if what then
          self:diag(
            node.s,
            node.e,
            SEV.WARN,
            ("%s in %s, column %d is not connected to anything"):format(what, row_name(model, r), c),
            r,
            c
          )
        end
      end
    end
  end

  -- rows shorter than the rest: the classic missing `\qw &`
  local longest = 0
  for r = 1, R do
    longest = math.max(longest, model.rows[r].len)
  end
  for r = 1, R do
    local len = model.rows[r].len
    if len < longest then
      local cell = model.cells[r][len]
      self:diag(
        cell.s,
        math.max(cell.s, cell.e),
        SEV.WARN,
        ("%s has %d cells but the longest row has %d; a missing cell shifts the rest of this wire left"):format(
          row_name(model, r),
          len,
          longest
        ),
        r,
        len
      )
    end
  end

  -- gate groups inside the circuit
  for _, g in ipairs(model.groups) do
    if g.r + g.wires - 1 > R or g.c + g.steps - 1 > longest then
      self:diag(
        g.src.s,
        g.src.e,
        SEV.WARN,
        ("\\gategroup covers %d rows x %d columns from %s, column %d, past the edge of the circuit"):format(
          g.wires,
          g.steps,
          row_name(model, g.r),
          g.c
        ),
        g.r,
        g.c
      )
    end
  end
end

-- ------------------------------------------------------------------- API

--- Which cell holds a buffer position? Returns r, c (or nil).
function M.cell_at(result, lnum, col)
  local p = result.parser
  local starts = p.starts
  local off
  for _, st in ipairs(starts) do
    if st.line == lnum then
      off = st.off + math.max(0, col - st.col)
      break
    end
  end
  if not off then
    return nil
  end
  local best_r, best_c
  for r, row in ipairs(result.model.cells) do
    for c, cell in pairs(row) do
      -- a cell owns its text up to and including the & that ends it
      if off >= cell.s and off <= cell.e + 1 then
        return r, c
      end
      if off >= cell.s then
        best_r, best_c = r, c
      end
    end
  end
  return best_r, best_c
end

--- The circuit as plain data for the renderer.
function M.to_render(result, macros)
  local model = result.model
  local function lab(s)
    return macros_mod.expand(s or "", macros)
  end
  local out = {
    nrows = model.nrows,
    ncols = model.ncols,
    rows = {},
    nodes = {},
    vlines = {},
    hlines = {},
    bundles = {},
    slices = {},
    groups = {},
    marks = {},
  }
  for r, row in ipairs(model.rows) do
    out.rows[r] = { len = row.len, segs = row.segs }
  end
  for r = 1, model.nrows do
    for c, cell in pairs(model.cells[r]) do
      local n = cell.node
      if n then
        out.nodes[#out.nodes + 1] = {
          id = n.id,
          r = r,
          c = c,
          k = n.k,
          label = lab(n.label),
          mode = n.mode,
          wires = n.wires,
          open = n.open or nil,
          name = n.name,
          severe = n.severe or nil,
        }
      end
    end
  end
  for _, v in ipairs(model.vlines) do
    if not v.bad then
      out.vlines[#out.vlines + 1] = { r = v.r, c = v.c, to = v.to, t = v.t }
    end
  end
  for _, h in ipairs(model.hlines) do
    out.hlines[#out.hlines + 1] = { r = h.r, c1 = h.c1, c2 = h.c2, t = h.t }
  end
  for _, b in ipairs(model.bundles) do
    out.bundles[#out.bundles + 1] = { r = b.r, c = b.c, label = lab(b.label) }
  end
  for _, s in ipairs(model.slices) do
    out.slices[#out.slices + 1] = { c = s.c, label = lab(s.label) }
  end
  for _, g in ipairs(model.groups) do
    out.groups[#out.groups + 1] = { r = g.r, c = g.c, wires = g.wires, steps = g.steps, label = lab(g.label) }
  end
  local marks = {}
  for _, d in ipairs(model.diags) do
    if d.r and d.c and d.severity <= SEV.WARN then
      local key = d.r .. ":" .. d.c
      marks[key] = math.min(marks[key] or 9, d.severity)
    end
  end
  for key, sev in pairs(marks) do
    local r, c = key:match("(%d+):(%d+)")
    out.marks[#out.marks + 1] = { r = tonumber(r), c = tonumber(c), sev = sev }
  end
  table.sort(out.marks, function(a, b)
    return a.r * 1000 + a.c < b.r * 1000 + b.c
  end)
  return out
end

--- Parse one environment. Returns { env, parser, model, diags }.
function M.parse_env(lines, env, macros)
  local p = Parser.new(lines, env, macros)
  if env.unterminated then
    p.diags[#p.diags + 1] = {
      lnum = env.b_line,
      col = env.b_col,
      end_lnum = env.b_line,
      end_col = env.s_col,
      severity = SEV.ERROR,
      message = "this quantikz environment is never closed with \\end{quantikz}",
    }
  end
  local rows = p:split()
  local model = p:build(rows)
  p:check(model)
  return { env = env, parser = p, model = model, diags = p.diags }
end

--- Parse every quantikz environment in a buffer.
function M.parse_buffer(lines)
  local macros = macros_mod.collect(lines)
  local results = {}
  for _, env in ipairs(M.find_envs(lines)) do
    results[#results + 1] = M.parse_env(lines, env, macros)
  end
  return results, macros
end

return M
