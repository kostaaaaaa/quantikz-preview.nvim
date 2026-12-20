-- Installing the renderer: the prebuilt binary from the GitHub release that
-- matches this checkout, else `cargo build --release`, else the latest
-- release's binary. Runs in lazy.nvim's build coroutine (build.lua at the
-- plugin's root), in :Quantikz build's own, or blocking under `nvim -l`.

local M = {}

M.releases = "https://github.com/kostaaaaaa/quantikz-preview.nvim/releases"
local NAME = "quantikz-render"

function M.binary(root)
  return root .. "/target/release/" .. NAME
end

--- The release asset for this machine, or nil when no binary is built for it.
function M.asset()
  local u = vim.uv.os_uname()
  local os = ({ Linux = "linux", Darwin = "macos" })[u.sysname]
  local arch = ({ x86_64 = "x86_64", amd64 = "x86_64", aarch64 = "aarch64", arm64 = "aarch64" })[u.machine]
  return os and arch and ("%s-%s-%s"):format(NAME, arch, os) or nil
end

--- Run a command. Inside a coroutine it yields until the command is done,
--- so Neovim stays responsive during a cargo build.
local function run(cmd, opts)
  local co, main = coroutine.running()
  if not co or main then
    local ok, r = pcall(function()
      return vim.system(cmd, opts or {}):wait()
    end)
    return ok and r or { code = -1, stdout = "", stderr = tostring(r) }
  end
  local result
  local ok, err = pcall(vim.system, cmd, opts or {}, function(r)
    result = r
  end)
  if not ok then
    return { code = -1, stdout = "", stderr = tostring(err) }
  end
  while not result do
    coroutine.yield()
  end
  return result
end

local function tail(s, n)
  local lines = vim.split(vim.trim(s or ""), "\n")
  return table.concat(vim.list_slice(lines, math.max(1, #lines - (n or 10) + 1)), "\n")
end

--- The release tag the checkout is at, if it is at one.
function M.tag(root)
  local r = run({ "git", "-C", root, "describe", "--tags", "--exact-match", "HEAD" })
  return r.code == 0 and vim.trim(r.stdout) or nil
end

local function sha256(path)
  for _, cmd in ipairs({ { "sha256sum", path }, { "shasum", "-a", "256", path } }) do
    if vim.fn.executable(cmd[1]) == 1 then
      local r = run(cmd)
      return r.code == 0 and r.stdout:match("^%x+") or nil
    end
  end
end

--- Download `asset` from releases/<where> (download/<tag> or latest/download),
--- check it against its .sha256 file and that it runs, then put it in place.
local function download(root, where, asset)
  if vim.fn.executable("curl") ~= 1 then
    return false, "curl isn't installed"
  end
  local url = ("%s/%s/%s"):format(M.releases, where, asset)
  local bin = M.binary(root)
  vim.fn.mkdir(vim.fs.dirname(bin), "p")
  local tmp = bin .. ".download"
  local r = run({ "curl", "-fsSL", "--retry", "2", "-o", tmp, url })
  if r.code ~= 0 then
    os.remove(tmp)
    return false, ("%s: %s"):format(url, tail(r.stderr, 2))
  end
  local sums = run({ "curl", "-fsSL", "--retry", "2", url .. ".sha256" })
  local want = sums.code == 0 and sums.stdout:match("^%x+")
  local got = sha256(tmp)
  if not want or (got and got:lower() ~= want:lower()) then
    os.remove(tmp)
    return false, want and "the download's checksum doesn't match" or "no checksum for " .. url
  end
  vim.uv.fs_chmod(tmp, 493) -- 0755
  local v = run({ tmp, "--version" })
  if v.code ~= 0 then
    os.remove(tmp)
    return false, "the downloaded renderer doesn't run: " .. tail(v.stderr, 2)
  end
  -- a rename: a renderer still running keeps its old file
  local ok, err = os.rename(tmp, bin)
  if not ok then
    os.remove(tmp)
    return false, err
  end
  return true
end

--- Install the renderer. `log` gets progress messages. Returns ok, message.
function M.run(root, log)
  log = log or function() end
  local asset, tag = M.asset(), M.tag(root)
  local problems = {}
  if asset and tag then
    log("downloading the " .. tag .. " renderer")
    local ok, err = download(root, "download/" .. tag, asset)
    if ok then
      return true, "installed the " .. tag .. " renderer"
    end
    problems[#problems + 1] = "download failed: " .. err
  end
  if vim.fn.executable("cargo") == 1 then
    log("building the renderer with cargo (a minute or two the first time)")
    local r = run({ "cargo", "build", "--release", "--locked" }, { cwd = root })
    if r.code == 0 then
      return true, "built the renderer"
    end
    problems[#problems + 1] = "cargo build failed:\n" .. tail(r.stderr)
  elseif asset and not tag then
    log("downloading the latest released renderer")
    local ok, err = download(root, "latest/download", asset)
    if ok then
      return true, "installed the latest released renderer; this checkout isn't a release,"
        .. " so if the preview misbehaves, install Rust and run :Quantikz build"
    end
    problems[#problems + 1] = "download failed: " .. err
  end
  if not asset then
    local u = vim.uv.os_uname()
    problems[#problems + 1] = ("there is no prebuilt renderer for %s on %s"):format(u.sysname, u.machine)
  end
  if vim.fn.executable("cargo") ~= 1 then
    problems[#problems + 1] = "to build it yourself, install Rust (https://rustup.rs) and run :Quantikz build"
  end
  return false, table.concat(problems, "\n")
end

return M
