# quantikz-preview.nvim

Live preview and checks for [quantikz](https://ctan.org/pkg/quantikz) quantum circuits while you
write LaTeX in Neovim. No TeX run is involved, so a redraw takes milliseconds, not seconds.

- **Preview.** Put the cursor inside a `quantikz` environment and the circuit appears in a float
  at the top or bottom of the window, whichever side is away from the circuit. If you scroll the
  circuit under the float, the float moves to the other edge. The cell under the cursor is
  outlined, and its column is shaded. The drawing follows every keystroke, in insert mode too.
- **Checks.** Every circuit in the file is checked as you type. Problems show up as diagnostics
  and are marked in the drawing, red for errors and yellow for warnings.
- **Export.** `:Quantikz export` writes the circuit under the cursor to an SVG, PDF or PNG file,
  for notes or slides, without compiling the document.

[`examples/circuits-demo.tex`](examples/circuits-demo.tex) has working circuits and three
planted mistakes to try it on.

## What it catches

| Mistake | LaTeX | quantikz-preview |
|---|---|---|
| A missing cell (`\qw &`) | nothing: the rest of the wire shifts silently | warns that the row is short; the control or target that no longer lines up is flagged too |
| Two gates in one cell (a missing `&`) | dozens of cryptic errors | "`\targ{}` and `\gate{X}` are in the same cell; is an & missing?" |
| A typo such as `\gaet` | "Undefined control sequence", and the picture is still drawn | "unknown command `\gaet`; did you mean `\gate`?" |
| `\ctrl{3}` past the last wire | "No shape named …", plus a slanted line | "`\ctrl` points to row 4, but this circuit has 3 rows" |
| A control line ending on an empty spot, a measurement or a label | nothing | warning |
| A target, `\targX` or `\control` that nothing connects to | nothing | warning |
| `\swap` without a `\targX{}` at the other end | nothing | warning |
| `\gate[3]` running past the bottom, or a gate under a multi-row gate | an error, or nothing | error / warning |
| `\targ` with no `{}`, an unclosed `{`, a missing `\end{quantikz}` | errors | errors at the right place |

Your own `\newcommand`, `\def` and `\DeclareMathOperator` macros in the same file are expanded,
in cells and in labels.

## Requirements

- Neovim 0.10 or newer.
- Nothing else: the circuits are drawn by `quantikz-render`, a small program (about 3 MB, fonts
  included) that comes with the plugin. It is downloaded from the plugin's GitHub release for
  Linux and macOS on x86_64 and arm64 (with `curl`). On other systems, or on a checkout that
  isn't a release, it is built with [cargo](https://rustup.rs) instead.
- For the preview: kitty or Ghostty, which support the kitty graphics protocol's Unicode
  placeholders (WezTerm does not). tmux works with `allow-passthrough`, which is turned on
  automatically. Over SSH the image bytes are sent through the terminal. The checks and the
  export work in any terminal.

## Install

With [lazy.nvim](https://github.com/folke/lazy.nvim):

```lua
{
  "kostaaaaaa/quantikz-preview.nvim",
  ft = { "tex", "plaintex" },
  opts = {},
}
```

lazy.nvim runs the plugin's `build.lua` when it installs or updates the plugin, and that
installs the renderer. With any other plugin manager, add the repository, call
`require("quantikz-preview").setup()`, and run `:Quantikz build` once after installing and after
each update.

Options, with their defaults:

```lua
opts = {
  binary = nil,        -- the renderer to run; nil uses the one :Quantikz build installed
  scale = 1.0,         -- drawing size; 1.0 makes labels about as tall as your text
  max_height = 0.45,   -- the float uses at most this fraction of the window height
  debounce = 25,       -- ms after a keystroke before redrawing
  lint_debounce = 120, -- ms after a keystroke before re-checking
  diagnostics = true,
  preview = true,
  hide_snacks_math = true, -- see "snacks.nvim" below
  export = {
    format = "svg",    -- for a path without an extension: "svg", "pdf" or "png"
    scale = 1.0,       -- 1.0 makes gate labels about 12 pt tall
    density = 3,       -- PNG only: pixels per point
    fg = "#000000",
    background = nil,  -- nil: transparent; or a colour such as "#ffffff"
  },
}
```

## Commands

- `:Quantikz preview [on|off|toggle]`
- `:Quantikz diagnostics [on|off|toggle]`
- `:Quantikz export [file]`: write the circuit under the cursor to a file (see below)
- `:Quantikz status`: renderer state, the last redraw's timing, and renderer errors
- `:Quantikz restart`: restart the renderer process
- `:Quantikz build`: install the renderer again (download, or `cargo build --release`)

For a mapping, call the Lua function:

```lua
vim.keymap.set("n", "<leader>qe", function() require("quantikz-preview").export() end, { desc = "Export circuit" })
```

## Export

`:Quantikz export qft.svg` writes the circuit under the cursor. The extension picks the format:

- `.svg` and `.pdf` are vector: lines are paths and labels are glyph outlines, so they scale
  cleanly and need no fonts.
- `.png` is drawn at `export.density` pixels per point (3 by default).

With no file name, the circuit goes next to the `.tex` file as `<name>-circuit<n>.<format>`,
where `<n>` counts the circuits from the top of the file. A path without an extension gets
`export.format`.

The export is the whole circuit, in black on a transparent background (see `export.fg` and
`export.background`), with gates filled white as quantikz draws them. The cursor's outline and
the problem marks are left out. A circuit with errors still exports, with a warning. Like the
preview, it is drawn by this plugin rather than by quantikz, so for a paper, use the PDF LaTeX
makes.

## How it works

```
buffer ──► lua/quantikz-preview/parser.lua ──► diagnostics
           (rows, cells, commands, checks)
                     │ circuit as JSON (one line)
                     ▼
           quantikz-render  (src/, Rust; long-running; tiny-skia + RaTeX)
                     │ PNG, sized to whole terminal cells
                     ▼
           lua/quantikz-preview/float.lua + kitty.lua ──► float ──► kitty
```

- **Parser** (`parser.lua`, `macros.lua`). It splits the environment at top-level `\\` and `&`
  and reads each cell's commands with their `[]`/`{}` arguments, the way LaTeX would. It then
  builds a model of nodes, vertical lines and wire types, including `\setwiretype`,
  `\wireoverride` and `\cw`. Parsing all of a file's circuits takes a few milliseconds; an
  8 × 60 circuit takes about 3.5 ms.
- **Renderer** (`src/`). One process per Neovim, reading JSON requests on stdin. Gate labels are
  typeset by [RaTeX](https://github.com/erweixin/RaTeX), a Rust port of KaTeX, in the KaTeX
  fonts (Computer Modern), which are built into the binary, and cached as glyph outlines. A
  small prelude adds what KaTeX lacks, such as `\ketbra`, `\proj` and the physics package's
  `\braket{a}{b}`. Frames are drawn with tiny-skia; exports go through the same drawing code to
  SVG and PDF. Gate boxes clear what is behind them, like quantikz's white fill, but stay
  transparent on your background.
  A circuit wider than the window is first shrunk, by up to 25%. If it still doesn't fit, it is
  shown at full size, centred on the cursor's column, with badges counting the hidden columns.
- **Speed.** Typical circuits redraw in 1–5 ms. An 8-qubit × 60-column circuit takes about
  17 ms (quantikz needs about 15 s for it). The renderer is ready a few milliseconds after it
  starts; it is launched when you open a `.tex` file that has a circuit. Bursts of typing are
  combined into one redraw, and the preview is left alone when the cursor moves within one
  cell.
- **Display.** Each frame is a new PNG in `$XDG_RUNTIME_DIR` (RAM). It goes straight to kitty
  (`kitty.lua`), with no conversion step and no loading text. kitty reads the file itself, and
  the float holds kitty's Unicode placeholder characters, which kitty paints the image over.
  Frames alternate between two image ids: the new frame is sent under the id that isn't on
  screen, then the placeholders switch to it in one redraw. So the float never shows an empty
  or half-drawn frame, and kitty never holds more than two of its images.
- **Placement** (`float.lua`). The float opens on the side with more room around the circuit,
  measured in screen rows, so wrapped lines, folds and virtual lines count as what they take on
  screen. It stays on that side until an edit or a scroll would put the circuit under it. A
  circuit taller than the room it leaves gets the float on the side away from the cursor.

## Limits

- **It's a preview, not quantikz.** It draws the same grid with the same wires and connections,
  but spacing and shapes are its own, so check final layout in the PDF. Labels go through
  KaTeX's rules (RaTeX). If one can't be typeset, the preview shows plain text and adds a
  hint-level diagnostic; LaTeX may still be fine with it.
- **Some quantikz commands are only placeholders:** `\permute`, `\wave`, `\sliceallr`,
  `\makeebit` and a few rarer ones are drawn as grey boxes, with a hint.
- **Macros must be in the same file.** Macros from `\input`/`\usepackage` files aren't seen. A
  command that is unknown here, and not close to a quantikz name, is reported at INFO level and
  drawn as a box.

## snacks.nvim

snacks.nvim's image module previews every `$...$` under the cursor in its own float. Inside a
circuit, that would open a second float next to this one for labels such as `$q_0$`, with
snacks' "… loading" text while LaTeX runs. So while the circuit preview is on, quantikz-preview
tells snacks there is no equation under the cursor when the cursor is inside a circuit. It does
this by wrapping snacks' `image.doc.at_cursor`. Equations everywhere else preview through snacks
as before. To turn this off, set `hide_snacks_math = false`.

## Tests

```sh
tests/run.sh   # the renderer (cargo test), the parser and checks, the kitty display path,
               # export, and installing the renderer
```

CI runs them on Neovim 0.10 (the oldest supported), stable and nightly. Pushing a `v*` tag builds
the renderer for each platform and attaches it to the tag's GitHub release
(`.github/workflows/release.yml`), which is where `build.lua` downloads it from.

## License

MIT. The renderer binary includes [RaTeX](https://github.com/erweixin/RaTeX) (MIT) and the KaTeX
fonts (SIL Open Font License 1.1).
