-- Macros defined in the buffer (\newcommand, \def, \DeclareMathOperator), so
-- circuits using your own shorthands read the way LaTeX reads them. Macros
-- from other files are not seen.

local M = {}

local function trim(s)
  return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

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

local function skip_ws(text, i)
  return text:find("[^%s]", i) or (#text + 1)
end

--- `\name` or `{\name}` at i -> name, next index
local function read_name(text, i)
  local j = skip_ws(text, i)
  if text:sub(j, j) == "{" then
    local inner, after = read_balanced(text, j, "{", "}")
    local name = inner and trim(inner):match("^\\(%a+)$")
    return name, after
  end
  local name = text:match("^\\(%a+)", j)
  if name then
    return name, j + 1 + #name
  end
  return nil, j
end

--- Collect macro definitions: name -> { nargs, default, body }.
function M.collect(lines)
  local quantikz = require("quantikz-preview.parser")
  local parts = {}
  for i, line in ipairs(lines) do
    parts[i] = quantikz.strip_comment(line)
  end
  local text = table.concat(parts, "\n")
  local macros = {}

  local pos = 1
  while true do
    local s, e, cmd = text:find("\\(%a+)", pos)
    if not s then
      break
    end
    pos = e + 1
    if cmd == "newcommand" or cmd == "renewcommand" or cmd == "providecommand" then
      local i = e + 1
      if text:sub(i, i) == "*" then
        i = i + 1
      end
      local name, after = read_name(text, i)
      if name then
        i = skip_ws(text, after)
        local nargs, default = 0, nil
        if text:sub(i, i) == "[" then
          local inner, a2 = read_balanced(text, i, "[", "]")
          nargs = tonumber(trim(inner or "")) or 0
          i = skip_ws(text, a2)
          if text:sub(i, i) == "[" then
            local inner, a3 = read_balanced(text, i, "[", "]")
            default = inner or ""
            i = skip_ws(text, a3)
          end
        end
        if text:sub(i, i) == "{" then
          local body, a4 = read_balanced(text, i, "{", "}")
          if body and not (cmd == "providecommand" and macros[name]) then
            macros[name] = { nargs = nargs, default = default, body = body }
          end
          pos = a4
        end
      end
    elseif cmd == "def" then
      local name = text:match("^\\(%a+)", e + 1)
      if name then
        local i = e + 2 + #name
        -- only parameterless \def\name{...}
        if text:sub(i, i) == "{" then
          local body, after = read_balanced(text, i, "{", "}")
          if body then
            macros[name] = { nargs = 0, body = body }
          end
          pos = after
        end
      end
    elseif cmd == "DeclareMathOperator" then
      local i = e + 1
      if text:sub(i, i) == "*" then
        i = i + 1
      end
      local name, after = read_name(text, i)
      local j = skip_ws(text, after)
      if name and text:sub(j, j) == "{" then
        local body, a2 = read_balanced(text, j, "{", "}")
        if body then
          macros[name] = { nargs = 0, body = "\\operatorname{" .. body .. "}" }
        end
        pos = a2
      end
    end
  end
  return macros
end

--- The arguments of a macro call starting just after `\name` at i, and the
--- index after the call.
local function read_args(text, i, macro)
  local args = {}
  local first = 1
  if macro.default ~= nil then
    local j = skip_ws(text, i)
    if text:sub(j, j) == "[" then
      local inner, after = read_balanced(text, j, "[", "]")
      args[1] = inner or ""
      i = after
    else
      args[1] = macro.default
    end
    first = 2
  end
  for k = first, macro.nargs do
    local j = skip_ws(text, i)
    local ch = text:sub(j, j)
    if ch == "{" then
      local inner, after = read_balanced(text, j, "{", "}")
      args[k] = inner or ""
      i = after
    elseif ch == "\\" then
      local tok = text:match("^\\%a+", j) or text:sub(j, j + 1)
      args[k] = tok
      i = j + #tok
    elseif ch ~= "" then
      args[k] = ch
      i = j + 1
    else
      args[k] = ""
    end
  end
  return args, i
end

--- Index just after a call of `macro` whose name ends at i - 1.
function M.call_end(text, i, macro)
  local _, after = read_args(text, i, macro)
  return after
end

local function substitute(body, args)
  return (body:gsub("#(%d)", function(d)
    return args[tonumber(d)] or ""
  end))
end

--- Expand every user macro in `text`, nested ones too, up to a depth limit.
function M.expand(text, macros, depth)
  depth = depth or 0
  if depth > 8 or not text or text == "" or not next(macros or {}) then
    return text
  end
  local out, pos, changed = {}, 1, false
  while true do
    local s, e, name = text:find("\\(%a+)", pos)
    if not s then
      out[#out + 1] = text:sub(pos)
      break
    end
    local macro = macros[name]
    if macro then
      local args, after = read_args(text, e + 1, macro)
      out[#out + 1] = text:sub(pos, s - 1)
      local body = substitute(macro.body, args)
      -- keep `\foo bar` from turning into `\foobodybar`
      if after <= #text and body:match("\\%a+$") and text:sub(after, after):match("%a") then
        body = body .. " "
      end
      out[#out + 1] = body
      pos = after
      changed = true
    else
      out[#out + 1] = text:sub(pos, e)
      pos = e + 1
    end
  end
  local result = table.concat(out)
  if changed then
    return M.expand(result, macros, depth + 1)
  end
  return result
end

return M
