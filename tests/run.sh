#!/bin/sh
# Run every test. $PYTHON picks the Python with pycairo and matplotlib.
set -e
cd "$(dirname "$0")/.."
nvim -l tests/test_quantikz.lua
nvim -l tests/test_preview.lua
nvim -l tests/test_export.lua
"${PYTHON:-python3}" tests/test_render.py
