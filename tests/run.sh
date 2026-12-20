#!/bin/sh
# Run every test: the renderer's own (cargo), then the plugin's, which start
# the renderer that cargo just built.
set -e
cd "$(dirname "$0")/.."
cargo build --release --locked
cargo test --release --locked
nvim -l tests/test_quantikz.lua
nvim -l tests/test_preview.lua
nvim -l tests/test_export.lua
nvim -l tests/test_build.lua
