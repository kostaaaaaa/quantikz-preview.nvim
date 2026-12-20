-- Tests for installing the renderer (lua/quantikz-preview/build.lua), offline:
-- releases are a folder served through file:// URLs, and cargo is hidden.
-- Run: nvim -l tests/test_build.lua (after cargo build --release)
local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
local build = dofile(root .. "/lua/quantikz-preview/build.lua")

local pass, fail = 0, 0
local function check(name, ok, detail)
  if ok then
    pass = pass + 1
  else
    fail = fail + 1
    print("FAIL " .. name .. (detail ~= nil and ("\n     " .. vim.inspect(detail)) or ""))
  end
end

local function sh(cmd, cwd)
  local r = vim.system(cmd, { cwd = cwd }):wait()
  assert(r.code == 0, table.concat(cmd, " ") .. ": " .. r.stderr)
  return r.stdout
end

local real = root .. "/target/release/quantikz-render"
assert(vim.fn.executable(real) == 1, "build the renderer first: cargo build --release")
local asset = build.asset()
assert(asset, "no release asset for this machine")

local tmp = vim.fn.tempname()
local rel, plugin = tmp .. "/releases", tmp .. "/plugin"
local function publish(where, bytes_from, sum)
  vim.fn.mkdir(rel .. "/" .. where, "p")
  local path = rel .. "/" .. where .. "/" .. asset
  sh({ "cp", bytes_from, path })
  local digest = sum or vim.split(sh({ "sha256sum", path }), " ")[1]
  vim.fn.writefile({ digest .. "  " .. asset }, path .. ".sha256")
end
build.releases = "file://" .. rel

-- a checkout at a release tag
vim.fn.mkdir(plugin, "p")
sh({ "git", "init", "-q" }, plugin)
sh({ "git", "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "--allow-empty", "-m", "x" }, plugin)
sh({ "git", "tag", "v9.9.9" }, plugin)

local real_exec = vim.fn.executable
vim.fn.executable = function(name) -- no Rust toolchain
  return name == "cargo" and 0 or real_exec(name)
end

check("finds the tag", build.tag(plugin) == "v9.9.9", build.tag(plugin))

publish("download/v9.9.9", real)
local ok, msg = build.run(plugin)
local bin = build.binary(plugin)
check("downloads the tag's renderer", ok and msg:find("v9.9.9", 1, true), msg)
check("... which runs", vim.system({ bin, "--version" }):wait().stdout:find("quantikz%-render"))
check("... and leaves no temporary file", vim.uv.fs_stat(bin .. ".download") == nil)

os.remove(bin)
publish("download/v9.9.9", real, string.rep("0", 64))
ok, msg = build.run(plugin)
check("refuses a bad checksum", not ok and msg:find("checksum") and not vim.uv.fs_stat(bin), msg)
check("... and says how to build it", msg:find("rustup", 1, true), msg)

os.remove(rel .. "/download/v9.9.9/" .. asset)
ok, msg = build.run(plugin)
check("a missing release is reported", not ok and msg:find("download failed"), msg)

-- a checkout between releases, no cargo: the latest release
sh({ "git", "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "--allow-empty", "-m", "y" }, plugin)
publish("latest/download", real)
ok, msg = build.run(plugin)
check("between releases: the latest release", ok and msg:find("latest") and vim.uv.fs_stat(bin), msg)

-- with cargo, a checkout between releases builds from source
vim.fn.executable = real_exec
local log = {}
ok, msg = build.run(plugin, function(m)
  log[#log + 1] = m
end)
check("with cargo, it builds (and fails here: no Cargo.toml)", not ok and msg:find("cargo build failed"), msg)
check("progress is reported", log[1] and log[1]:find("cargo"), log)

vim.fn.delete(tmp, "rf")
print(("%d/%d checks passed"):format(pass, pass + fail))
if fail > 0 then
  os.exit(1)
end
