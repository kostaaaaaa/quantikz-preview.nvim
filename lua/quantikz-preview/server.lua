-- The long-running renderer process (quantikz-render, built from src/): one
-- JSON line per request and per reply. One request is in flight at a time; a
-- newer preview request replaces the waiting one, so a burst of typing is
-- drawn once. Exports (`keep`) queue separately and always run.

local M = {}

local root = vim.fs.dirname(vim.fs.dirname(vim.fs.dirname(debug.getinfo(1, "S").source:sub(2))))
M.root = root

-- requests and replies have this shape; quantikz-render reports its own
M.PROTOCOL = 1

local job ---@type integer?
local ready = false
local partial = ""
local stderr = {}
local inflight ---@type {id: integer, cb: fun(resp: table)}?
local pending ---@type {payload: table, cb: fun(resp: table)}?
local queue = {} ---@type {payload: table, cb: fun(resp: table)}[] requests that must run
local next_id = 0
local failed_at ---@type integer?

M.binary = nil ---@type string? a renderer of the user's choosing

--- The renderer: the `binary` option, else the one `:Quantikz build` made.
function M.path()
  if M.binary then
    return vim.fn.expand(M.binary)
  end
  return require("quantikz-preview.build").binary(root)
end

local function send(payload, cb, keep)
  next_id = next_id + 1
  payload.id = next_id
  inflight = { id = next_id, cb = cb, keep = keep }
  vim.fn.chansend(job, vim.json.encode(payload) .. "\n")
end

local function flush_pending()
  if not ready or inflight then
    return
  end
  local p = table.remove(queue, 1)
  if not p then
    p, pending = pending, nil
  end
  if p then
    send(p.payload, p.cb, p.keep)
  end
end

local function on_line(line)
  if line == "" then
    return
  end
  local ok, msg = pcall(vim.json.decode, line)
  if not ok or type(msg) ~= "table" then
    return
  end
  if msg.ready then
    ready = true
    M.startup_ms, M.version = msg.ms, msg.version
    if msg.protocol ~= M.PROTOCOL then
      vim.schedule(function()
        vim.notify(
          ("quantikz-preview: the renderer (%s) doesn't match the plugin: run :Quantikz build"):format(
            tostring(msg.version)
          ),
          vim.log.levels.WARN
        )
      end)
    end
    flush_pending()
    return
  end
  if inflight and msg.id == inflight.id then
    local cb = inflight.cb
    inflight = nil
    cb(msg)
    flush_pending()
  end
end

function M.running()
  return job ~= nil
end

function M.start()
  if job then
    return true
  end
  -- after a crash, wait 10 s before trying again
  if failed_at and vim.uv.now() - failed_at < 10000 then
    return false
  end
  local bin = M.path()
  if vim.fn.executable(bin) ~= 1 then
    failed_at = vim.uv.now()
    vim.notify(
      "quantikz-preview: the circuit renderer isn't installed. Run :Quantikz build"
        .. " (lazy.nvim does this when it installs the plugin).",
      vim.log.levels.ERROR
    )
    return false
  end
  ready, partial, stderr, inflight = false, "", {}, nil
  local ok, id = pcall(vim.fn.jobstart, { bin }, {
    stdin = "pipe",
    on_stdout = function(id, data)
      if id ~= job then
        return
      end
      data[1] = partial .. data[1]
      partial = data[#data]
      for i = 1, #data - 1 do
        on_line(data[i])
      end
    end,
    on_stderr = function(id, data)
      if id ~= job then
        return
      end
      for _, l in ipairs(data) do
        if l ~= "" then
          stderr[#stderr + 1] = l
          if #stderr > 40 then
            table.remove(stderr, 1)
          end
        end
      end
    end,
    on_exit = function(id, code)
      -- a process M.stop() already let go of (after a restart, `job` is new)
      if id ~= job then
        return
      end
      local lost = queue
      if inflight and inflight.keep then
        table.insert(lost, 1, inflight)
      end
      job, ready, inflight, pending, queue = nil, false, nil, nil, {}
      failed_at = vim.uv.now()
      local tail = table.concat(vim.list_slice(stderr, math.max(1, #stderr - 8)), "\n")
      vim.schedule(function()
        for _, q in ipairs(lost) do
          q.cb({ error = "the renderer stopped" })
        end
        vim.notify(
          ("quantikz-preview: the circuit renderer stopped (exit %d).\n%s"):format(code, tail),
          vim.log.levels.ERROR
        )
      end)
    end,
  })
  if not ok or id <= 0 then
    failed_at = vim.uv.now()
    vim.notify("quantikz-preview: could not start " .. bin, vim.log.levels.ERROR)
    return false
  end
  job = id
  return true
end

--- Queue a render; `cb` gets the reply ({path, w, h, ...} or {error}). A
--- waiting request is replaced and its callback never runs, unless `keep`:
--- then it waits its turn and always gets a reply.
---@return boolean queued false when the renderer can't be started
function M.request(payload, cb, keep)
  if not M.start() then
    return false
  end
  if keep then
    queue[#queue + 1] = { payload = payload, cb = cb, keep = true }
    flush_pending()
  elseif inflight or not ready then
    pending = { payload = payload, cb = cb }
  else
    send(payload, cb)
  end
  return true
end

function M.stop()
  if job then
    pcall(vim.fn.jobstop, job)
  end
  local lost = queue
  if inflight and inflight.keep then
    table.insert(lost, 1, inflight)
  end
  job, ready, inflight, pending, queue = nil, false, nil, nil, {}
  failed_at = nil -- a restart (or a new build) may start it at once
  for _, q in ipairs(lost) do
    q.cb({ error = "the renderer was stopped" })
  end
end

function M.status()
  return {
    running = job ~= nil,
    ready = ready,
    binary = M.path(),
    version = M.version,
    startup_ms = M.startup_ms,
    stderr = stderr,
  }
end

return M
