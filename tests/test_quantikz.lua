-- Parser and checker tests. Run: nvim -l tests/test_quantikz.lua
local root = vim.fs.dirname(vim.fs.dirname(vim.fs.normalize(arg[0])))
vim.opt.rtp:prepend(root)
local q = require("quantikz-preview.parser")
local SEV = vim.diagnostic.severity

local failures, count = 0, 0
local function check(name, cond, detail)
  count = count + 1
  if not cond then
    failures = failures + 1
    print("FAIL " .. name .. (detail and ("\n     " .. detail) or ""))
  end
end

local function parse(src)
  local lines = vim.split(src, "\n", { plain = true })
  local results, macros = q.parse_buffer(lines)
  return results, macros, lines
end

local function messages(res)
  local out = {}
  for _, d in ipairs(res.diags) do
    out[#out + 1] = d.message
  end
  return table.concat(out, " | ")
end

local function has(res, pattern, sev)
  for _, d in ipairs(res.diags) do
    if d.message:find(pattern) and (not sev or d.severity == sev) then
      return d
    end
  end
end

-- the demo file: four clean circuits, three with planted mistakes ---------
do
  local lines = vim.fn.readfile(root .. "/examples/circuits-demo.tex")
  local results = q.parse_buffer(lines)
  check("demo has 7 circuits", #results == 7, #results)
  for i = 1, 4 do
    check("demo circuit " .. i .. " is clean", #results[i].diags == 0, messages(results[i]))
  end
  check("missing cell: short row", has(results[5], "has 5 cells but the longest row has 6", SEV.WARN), messages(results[5]))
  check("missing cell: control lands on meter", has(results[5], "ends on a measurement", SEV.WARN))
  check("missing cell: orphan target", has(results[5], "not connected", SEV.WARN))
  local typo = has(results[6], "unknown command \\gaet; did you mean \\gate%?", SEV.ERROR)
  check("typo found with suggestion", typo, messages(results[6]))
  local typo_line
  for i, l in ipairs(lines) do
    if l:find("\\gaet{", 1, true) and not l:find("^%%") then
      typo_line = i - 1
    end
  end
  check("typo is on the right line", typo and typo.lnum == typo_line, typo and typo.lnum)
  check("ctrl past the last wire", has(results[7], "points to row 4, but this circuit has 3 rows", SEV.ERROR))
end

-- structure ---------------------------------------------------------------
do
  local results = parse([[
\begin{quantikz}[row sep=0.3cm]
\lstick{$a$} & \gate{H} \\[2pt]
\lstick{$b$} & \gate{X} \\
\end{quantikz}]])
  local m = results[1].model
  check("options and \\\\[2pt] skipped; trailing \\\\ ignored", m.nrows == 2 and m.ncols == 2, m.nrows .. "x" .. m.ncols)
  check("clean", #results[1].diags == 0, messages(results[1]))
end

do
  local results = parse([[
\begin{quantikz}
\lstick{q} & \gate{H} % a comment with & and \\ in it
 & \meter{} \\
\lstick{r} & \qw & \qw
\end{quantikz}]])
  check("comments are ignored", #results[1].diags == 0 and results[1].model.ncols == 3, messages(results[1]))
end

do
  local results = parse([[
\begin{quantikz}
\lstick{a} & \targ{} \gate{X} & \qw \\
\lstick{b} & \ctrl{-1} & \qw
\end{quantikz}]])
  check("two gates in one cell (missing &)", has(results[1], "are in the same cell; is an & missing", SEV.ERROR), messages(results[1]))
end

do
  local results = parse([[
\begin{quantikz}
\lstick{a} & \targ & \qw \\
\lstick{b} & \ctrl{-1} & \qw
\end{quantikz}]])
  check("\\targ without {}", has(results[1], "\\targ needs an argument", SEV.ERROR), messages(results[1]))
end

do
  local results = parse([[
\begin{quantikz}
\lstick{a} & \gate{H & \qw \\
\lstick{b} & \qw & \qw
\end{quantikz}]])
  check("unclosed brace", has(results[1], "never closed", SEV.ERROR), messages(results[1]))
end

do
  local results = parse([[
\begin{quantikz}
\lstick{a} & \gate{H} & \qw
]])
  check("unterminated environment", has(results[1], "never closed with \\end{quantikz}", SEV.ERROR), messages(results[1]))
end

-- multi-wire gates, sticks, swaps ----------------------------------------
do
  local results = parse([[
\begin{quantikz}
\lstick[2]{reg} & \gate[2]{U} & \swap{1} & \qw \\
                &             & \targX{} & \qw
\end{quantikz}]])
  check("gate[2], lstick[2], swap: clean", #results[1].diags == 0, messages(results[1]))
  local node = results[1].model.cells[1][2].node
  check("gate[2] has 2 wires", node.k == "gate" and node.wires == 2)
end

do
  local results = parse([[
\begin{quantikz}
\lstick{a} & \gate[3]{U} & \qw \\
\lstick{b} & \gate{X} & \qw
\end{quantikz}]])
  check("gate[3] past the bottom", has(results[1], "spans rows 1%-3, but this circuit has 2 rows", SEV.ERROR), messages(results[1]))
  check("node under a multi-row gate", has(results[1], "under the \\gate%[3%]", SEV.WARN), messages(results[1]))
end

do
  local results = parse([[
\begin{quantikz}
\lstick{a} & \swap{1} & \qw \\
\lstick{b} & \targ{} & \qw
\end{quantikz}]])
  check("swap without targX", has(results[1], "\\swap expects \\targX{}", SEV.WARN), messages(results[1]))
end

do
  local results = parse([[
\begin{quantikz}
\lstick{a} & \ctrl{1} & \qw \\
\lstick{b} &          & \qw
\end{quantikz}]])
  check("control to an empty spot", has(results[1], "ends on an empty spot", SEV.WARN), messages(results[1]))
end

do
  local results = parse([[
\begin{quantikz}
\lstick{a} & \ctrl{x} & \qw \\
\lstick{b} & \targ{} & \qw
\end{quantikz}]])
  check("non-numeric ctrl", has(results[1], "expects a whole number of rows", SEV.ERROR), messages(results[1]))
end

-- wires --------------------------------------------------------------------
do
  local results = parse([[
\begin{quantikz}
\lstick{a} & \gate{H} & \meter{} \setwiretype{c} & \cw & \gate{X} \\
\lstick{b} & \wireoverride{n} & \gate{Y} & \qw & \qw
\end{quantikz}]])
  local rows = results[1].model.rows
  check("wire into meter stays quantum", rows[1].segs[3] == "q", vim.inspect(rows[1].segs))
  check("wires after setwiretype{c} are classical", rows[1].segs[4] == "c" and rows[1].segs[5] == "c", vim.inspect(rows[1].segs))
  check("wireoverride{n} removes one wire", rows[2].segs[2] == "n" and rows[2].segs[3] == "q", vim.inspect(rows[2].segs))
end

-- text cells, unknown commands, macros ----------------------------------
do
  local results = parse([[
\begin{quantikz}
\lstick{a} & \ \ldots\ & \gate{H} \\
\lstick{b} & \ \ldots\ & \gate{H}
\end{quantikz}]])
  check("\\ \\ldots\\ is text, not an error", #results[1].diags == 0, messages(results[1]))
  check("text node", results[1].model.cells[1][2].node.k == "text")
end

do
  local results = parse([[
\begin{quantikz}
\lstick{a} & \mystery{H} & \qw
\end{quantikz}]])
  local d = has(results[1], "not a quantikz command", SEV.INFO)
  check("far-off unknown command is INFO", d, messages(results[1]))
end

do
  local results, macros = parse([[
\newcommand{\CNOT}[1]{\ctrl{#1}}
\newcommand{\Rz}[1][\theta]{R_z(#1)}
\DeclareMathOperator{\Had}{Had}
\begin{quantikz}
\lstick{a} & \CNOT{1} & \gate{\Rz} & \gate{\Rz[\pi]} & \gate{\Had} \\
\lstick{b} & \targ{}  & \qw        & \qw             & \qw
\end{quantikz}]])
  check("user macros expand at cell level", #results[1].diags == 0, messages(results[1]))
  local r = q.to_render(results[1], macros)
  local labels = {}
  for _, n in ipairs(r.nodes) do
    if n.k == "gate" then
      labels[n.c] = n.label
    end
  end
  check("macro with default arg", labels[3] == "R_z(\\theta)", labels[3])
  check("macro with given arg", labels[4] == "R_z(\\pi)", labels[4])
  check("DeclareMathOperator", labels[5] == "\\operatorname{Had}", labels[5])
end

-- cursor -> cell ------------------------------------------------------------
do
  local results = parse([[
\begin{quantikz}
\lstick{a} & \gate{H} & \ctrl{1} \\
\lstick{b} & \qw      & \targ{}
\end{quantikz}]])
  local res = results[1]
  local function at(lnum, col)
    local r, c = q.cell_at(res, lnum, col)
    return (r or 0) .. ":" .. (c or 0)
  end
  check("cursor on \\gate", at(1, 15) == "1:2", at(1, 15))
  check("cursor on \\targ", at(2, 26) == "2:3", at(2, 26))
  check("cursor on lstick", at(2, 3) == "2:1", at(2, 3))
end

-- speed ---------------------------------------------------------------------
do
  local rows = {}
  for r = 0, 7 do
    local cells = { ("\\lstick{$q_%d$}"):format(r) }
    for c = 1, 60 do
      cells[#cells + 1] = (c + r) % 3 == 0 and "\\gate{R_z(\\theta)}" or ""
    end
    rows[#rows + 1] = table.concat(cells, " & ")
  end
  local lines = vim.split("\\begin{quantikz}\n" .. table.concat(rows, " \\\\\n") .. "\n\\end{quantikz}", "\n")
  q.parse_buffer(lines)
  local t = vim.uv.hrtime()
  for _ = 1, 10 do
    q.parse_buffer(lines)
  end
  local ms = (vim.uv.hrtime() - t) / 1e7
  -- CI machines are too slow and noisy to time
  check("8x60 circuit parses in under 15 ms", vim.env.CI ~= nil or ms < 15, ("%.2f ms"):format(ms))
  print(("8x60 parse: %.2f ms"):format(ms))
end

print(("%d/%d checks passed"):format(count - failures, count))
os.exit(failures == 0 and 0 or 1)
