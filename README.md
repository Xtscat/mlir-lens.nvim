# mlir-lens.nvim

[![Tests](https://github.com/Xtscat/mlir-lens.nvim/actions/workflows/test.yml/badge.svg)](https://github.com/Xtscat/mlir-lens.nvim/actions/workflows/test.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)

English | [简体中文](README_zh.md)

A lightweight, zero-dependency Neovim plugin for reading cluttered MLIR IR files, inspecting pass-by-pass compiler transformations, and opening multi-gigabyte MLIR dumps without choking Neovim or LSP.

---

## Features

* **Pass List Navigation & SSA-Renumbering-Tolerant Diff (`diff:ssa`)**
  * Supports single-file `--mlir-print-ir-after-all` / `--mlir-print-ir-before-all` dumps, `--mlir-print-ir-tree-dir` directories (sorted in true numeric execution order, including nested passes like `0_0_`, `1_1_`), and standalone `.mlir` files.
  * Default `diff:ssa` mode ignores mechanical SSA (`%7 -> %3`, `%alloc_6 -> %alloc_8`, `%c0_i64_2 -> %c0_i64`) and block label (`^bb0 -> ^bb1`) renumbering while keeping real, valid MLIR text in buffers so `mlir-lsp-server` attaches cleanly.
  * Opens in a dedicated tabpage with zero stray buffers in your bufferline and a toggleable sidebar (`<leader>mp`).
* **Smart IR Decluttering (`<leader>mc`)**
  * Conceals verbose Op properties `<{...}>` (`<{…}>`), single-line attribute dictionaries `{...}` (`{…}`), long trailing Op type signatures ` : ...` (` : …`), long function/return types `-> ...`, parenthesized operand types, and `loc(...)` debug annotations while preserving short scalar types (`: i64`, `: f32`).
  * Uses `concealcursor = ""`: **moving the cursor onto any line automatically expands its full signature and attributes**; moving away folds them back.
* **Standalone MLIR Reading Tools (Works Without LSP & With Custom Dialects)**
  * **Scope-aware SSA/Symbol underline**: Placing the cursor on `%val`, `#attr`, `!type`, `@sym`, or `^bb` underlines all Uses and highlights the Def strictly inside the enclosing `func.func` / kernel scope (never mixes `%0` across functions).
  * **Def/Use jumps (`gD`, `]u`, `[u`)** that work even on out-of-tree custom dialects.
  * **Forward / Backward Dataflow Slicing (`<leader>ms` / `<leader>mS`)**: Recursively traces downstream consumers or upstream producers and dims all unrelated ops in the function (`<Esc>` clears).
* **Cross-Pass Op Evolution Tracking (`gl` / `]l` / `gp`)**
  * Works out of the box **without** `--mlir-print-debuginfo` via SSA-diff alignment and hunk mapping, and automatically leverages `#loc` / `fused[...]` / `callsite(...)` expansion when debuginfo is present.
* **Multi-GB Dump & Automatic Weight Elision (Pure Neovim / Lua)**
  * Streams 1–2 GB+ dumps in chunks using `libuv` (`O(1)` memory) and elides giant `dense<...>`, `sparse<...>`, and `{-# dialect_resources ... #-}` weight blobs on the fly into valid MLIR (`dense_resource<__elided__>`).

---

## Requirements

* Neovim `>= 0.10` (tested on Neovim `0.10`–`0.13`)
* Zero external plugin or CLI dependencies

---

## Installation

### [lazy.nvim](https://github.com/folke/lazy.nvim)

```lua
{
  "Xtscat/mlir-lens.nvim",
  ft = { "mlir" },
  cmd = { "MlirLens", "MlirLensClose", "MlirLensReload", "MlirLensToggleSidebar" },
  opts = {
    -- All options shown below are defaults; omit `opts` to use defaults directly
    prefix = "<leader>m", -- Buffer-local prefix (MLIR buffers only)
  },
}
```

### [packer.nvim](https://github.com/wbthomason/packer.nvim)

```lua
use({
  "Xtscat/mlir-lens.nvim",
  config = function()
    require("mlir_lens").setup()
  end,
})
```

### Neovim `vim.pack` (0.12+)

```lua
vim.pack.add({ "https://github.com/Xtscat/mlir-lens.nvim" })
require("mlir_lens").setup()
```

### Local Development / Project `.nvim.lua`

```lua
vim.opt.rtp:prepend("/path/to/mlir-lens.nvim")
vim.cmd.runtime("plugin/mlir_lens.lua")
require("mlir_lens").setup()
```

---

## Usage & Commands

* `:MlirLens [path]` — Open an `--mlir-print-ir-after-all` file, an `--mlir-print-ir-tree-dir` folder, or a single `.mlir` file. When `[path]` is omitted, auto-detects the current dump buffer or `./ir_dumps`.
* `:MlirLensToggleSidebar` — Hide or show the pass list sidebar.
* `:MlirLensReload` — Reload the dump from disk while keeping your current pass selection.
* `:MlirLensClose` — Close the viewer tab and clean up temporary cache files.

Opening any regular `*.mlir` file directly also enables buffer-local reading tools (SSA underline, `<leader>mc` declutter, `<leader>ms`/`<leader>mS` dataflow slicing, `gD`/`]u`/`[u` jumps, and automatic weight elision for files `>= 5 MB`).

---

## Keymaps

All keymaps are **strictly buffer-local** to MLIR Lens / `*.mlir` buffers and will never conflict with global mappings or other filetypes (such as Markdown plugins using `<leader>m`). Change the prefix anytime via `setup({ prefix = "<localleader>m" })`.

### Pass Sidebar

| Key | Action |
| --- | --- |
| `<CR>` | View `Prev vs Selected` (or pinned `[A] vs Selected`) |
| `a` | Pin / unpin base pass `[A]` |
| `f` | Toggle hiding unchanged `(nc)` passes |
| `<leader>mp` | Hide / show sidebar |
| `<leader>md` | Cycle diff mode (`ssa` / `raw` vimdiff / `off`) |
| `<leader>mc` | Toggle clean conceal (types, attrs, locs) |
| `<leader>mo` | Toggle full-line opposite highlight |
| `<leader>ml` | Toggle `clean` / `raw` loc mode |
| `r` | Reload dump from disk |
| `q` | Close viewer tab |

### Left / Right IR Panes & Standalone `*.mlir` Files

| Key | Scope | Action |
| --- | --- | --- |
| `<leader>mc` | Both | Toggle declutter (types, `<{...}>` / `{...}` attrs, `loc(...)`); cursor line auto-expands |
| `<leader>ms` / `<leader>mS` | Both | Forward (downward) / backward (upward) dataflow slice (`<Esc>` clears) |
| `gD` | Both | Go to SSA / `#attr` / `@sym` / `^bb` definition in scope |
| `]u` / `[u` | Both | Jump to next / previous occurrence of SSA / symbol in scope |
| `]c` / `[c` | Viewer | Jump to next / previous structural diff hunk |
| `]p` / `[p` | Viewer | Step to next / previous pass pair |
| `gl` / `]l` / `[l` | Viewer | Jump to / cycle matched Op or hunk in opposite pass |
| `gp` | Viewer | Open focused Before / After Op evolution popup |
| `<leader>md` | Viewer | Cycle diff mode (`ssa` / `raw` / `off`) |
| `<leader>mo` | Viewer | Toggle full-line opposite highlight |
| `<leader>ml` | Viewer | Toggle `clean` / `raw` loc mode |
| `<leader>mp` | Viewer | Hide / show pass sidebar |
| `<leader>mr` | Viewer | Reload dump from disk |
| `q` | Viewer | Close viewer tab |

---

## Configuration

```lua
require("mlir_lens").setup({
  prefix = "<leader>m",            -- Buffer-local prefix (mlir buffers only)
  sidebar_width = 40,
  default_mode = "clean",          -- "clean" (strip loc noise) | "raw" (keep locs with conceal)
  raw_conceal = true,              -- Conceal inline/trailing loc(...) in "raw" mode
  hide_types = true,               -- Enable declutter by default inside `:MlirLens`
  type_min_len = 12,               -- Keep short scalar types (`: i64`, `: f32`) visible
  attr_min_len = 12,               -- Min chars inside `<{...}>` / `{...}` before concealing
  diff_mode = "ssa",               -- "ssa" (anti-renumbering) | "raw" (vimdiff) | "off"
  max_loc_signs = 20,              -- Suppress gutter signs if a coarse loc expands to > N lines
  max_diff_lines = 50000,          -- BigFile guard: skip auto ssa-diff above N lines
  hide_unchanged = false,
  attach_mlir_files = true,        -- Enable reading tools on standalone `*.mlir` buffers

  -- Multi-GB streaming & weight elision
  auto_elide_big_mlir = true,      -- Intercept direct `nvim huge.mlir` (>= bigfile_bytes) via BufReadCmd
  bigfile_bytes = 5 * 1024 * 1024, -- 5 MB threshold for direct-open auto elision
  eager_diff_limit = 5 * 1024 * 1024, -- Above 5 MB, `:MlirLens` switches to lazy streaming
  max_dense_bytes = 256,           -- Elide `dense<...>` / `sparse<...>` payloads larger than N bytes
  max_resource_bytes = 4096,       -- Elide `{-# dialect_resources ... #-}` blocks larger than N bytes
  lru_max = 6,                     -- Max passes kept in Lua memory in lazy mode
  cache_dir = nil,                 -- nil => `<dump_dir>/.mlir_lens_cache` (keeps LSP root_dir happy)
})
```

---

## LSP Integration (Upstream vs. Custom Dialect Projects)

`mlir-lens.nvim` materializes each viewed pass as a valid, clean `.mlir` file inside `<dump_dir>/.mlir_lens_cache/s_<pid>/` (automatically cleaned up on close). Because the file lives inside your workspace directory and has `filetype=mlir`, your configured MLIR LSP attaches automatically — giving you `K` hover, `gd`/`gr` references, document symbols, and live verifier diagnostics on every pass.

### Option 1: Upstream Generic `mlir-lsp-server`

If your IR only uses upstream MLIR dialects (`func`, `arith`, `linalg`, `memref`, `affine`, `scf`, `tensor`, `vector`, `llvm`, etc.), point Neovim to the `mlir-lsp-server` binary built with LLVM/MLIR (Neovim 0.11+ native config):

```lua
vim.lsp.config("mlir_lsp_server", {
  cmd = { "/path/to/llvm-build/bin/mlir-lsp-server", "--log=error" },
  filetypes = { "mlir" },
  root_markers = { ".git", "CMakeLists.txt" },
})
vim.lsp.enable("mlir_lsp_server")
```

### Option 2: Building a Project-Specific LSP Server for Custom (Out-of-Tree) Dialects

Upstream `mlir-lsp-server` does **not** know about custom out-of-tree dialects and will report `Dialect '<my_dialect>' not found`. Because MLIR requires dialect parsers and verifiers to be compiled into `DialectRegistry`, you should build a thin ~15-line wrapper binary in your project:

**`tools/my-lsp-server/my-lsp-server.cpp`**

```cpp
#include "MyDialect/IR/MyDialect.h"
#include "mlir/IR/DialectRegistry.h"
#include "mlir/InitAllDialects.h"
#include "mlir/InitAllExtensions.h"
#include "mlir/Tools/mlir-lsp-server/MlirLspServerMain.h"

int main(int argc, char **argv) {
  mlir::DialectRegistry registry;
  mlir::registerAllDialects(registry);
  mlir::registerAllExtensions(registry);
  registry.insert<mlir::my_dialect::MyDialect>();
  // Register any custom dialect/transform extensions here as well.
  return mlir::failed(mlir::MlirLspServerMain(argc, argv, registry));
}
```

**`tools/my-lsp-server/CMakeLists.txt`**

```cmake
get_property(dialect_libs GLOBAL PROPERTY MLIR_DIALECT_LIBS)
get_property(conversion_libs GLOBAL PROPERTY MLIR_CONVERSION_LIBS)
get_property(extension_libs GLOBAL PROPERTY MLIR_EXTENSION_LIBS)

set(LIBS
  ${dialect_libs}
  ${conversion_libs}
  ${extension_libs}
  MLIRLspServerLib
  MLIRFuncAllExtensions
  MLIRIR
  MLIRParser
  MLIRSupport
  MyDialectLib
)

add_mlir_tool(my-lsp-server my-lsp-server.cpp DEPENDS ${LIBS})
target_link_libraries(my-lsp-server PRIVATE ${LIBS})
llvm_update_compile_flags(my-lsp-server)
```

Then configure project-local `.nvim.lua` (requires `vim.o.exrc = true` and `:trust`) to prefer your binary and fall back to upstream `mlir-lsp-server`:

```lua
local root = vim.fs.dirname(vim.fs.normalize(debug.getinfo(1, "S").source:gsub("^@", "")))
local custom_lsp = root .. "/build/tools/my-lsp-server/my-lsp-server"
local upstream_lsp = root .. "/build/llvm/bin/mlir-lsp-server"
local server = vim.fn.executable(custom_lsp) == 1 and custom_lsp or upstream_lsp

if vim.fn.executable(server) == 1 then
  vim.lsp.config("mlir_lsp_server", {
    cmd = { server, "--log=error" },
    filetypes = { "mlir" },
    root_dir = function(bufnr, on_dir)
      if vim.fs.relpath(root, vim.api.nvim_buf_get_name(bufnr)) then
        on_dir(root)
      end
    end,
  })
  vim.lsp.enable("mlir_lsp_server")
end
```

> **Important Pitfall — Never Print to `stdout` in Your Dialect!**
> `MlirLspServerMain` speaks JSON-RPC over `llvm::outs()` (`stdout`). If your custom dialect's `initialize()`, `~MyDialect()`, or `registerOps()` prints debug logs via `llvm::outs()`, it will corrupt the JSON-RPC stream and break the LSP client. Always use `llvm::errs()` or `LLVM_DEBUG(...)` instead.

---

## Handling Large IR Files (1–2 GB Dumps & Tensor Weights)

Real ML compiler dumps frequently reach 1–2 GB across 50–100 passes, mostly because raw tensor weights (`dense<...>`, `dense<"0x...">`, `dialect_resources`) are serialized inline. You can handle this at dump time **or** purely inside Neovim.

### Approach 1: Elide at Dump Time (When You Control the Compiler Command)

Adding `--mlir-elide-elementsattrs-if-larger` and `--mlir-print-ir-after-change` typically shrinks a 2 GB dump down to a few megabytes:

```bash
# Single-file dump
mlir-opt input.mlir --pass-pipeline="..." \
  --mlir-print-ir-after-all \
  --mlir-print-ir-after-change \
  --mlir-print-ir-module-scope \
  --mlir-elide-elementsattrs-if-larger=10 \
  --mlir-disable-threading \
  -o /dev/null 2> after_all.mlir

# Or directory tree dump (one file per pass)
mlir-opt input.mlir --pass-pipeline="..." \
  --mlir-print-ir-after-all \
  --mlir-print-ir-after-change \
  --mlir-print-ir-tree-dir=./ir_dumps \
  --mlir-elide-elementsattrs-if-larger=10 \
  --mlir-disable-threading
```

*(Optional: add `--mlir-print-debuginfo` if you want `#loc`-based cross-pass tracing for 1-to-N lowering / N-to-1 fusion. Without it, `mlir-lens.nvim` still works seamlessly using SSA-diff alignment.)*

### Approach 2: Pure Neovim Streaming & Weight Elision (When Production Scripts Cannot Be Changed)

In many production pipelines, dump scripts emit full weights and cannot be modified. `mlir-lens.nvim` handles 1–2 GB dumps **purely in Neovim/Lua with zero MLIR CLI involvement**:

1. **O(1)-Memory Streaming Pass Indexer**: Files larger than `eager_diff_limit` (default `5 MB`) are scanned in 4 MB `libuv` chunks to record only `[byte_start, byte_end]` per pass. The sidebar displays pass sizes (e.g., `22.4M`) and backfills exact `+N -M` counts lazily as you browse, with a bounded LRU cache (`lru_max = 6`).
2. **Cross-Chunk Streaming Weight Elider**: When loading a pass, a chunk-safe state machine streams 1 MB chunks and replaces giant `dense<...>` / `sparse<...>` payloads (`> 256 B`) with valid MLIR (`dense_resource<__elided__>`) and elides large `{-# dialect_resources ... #-}` blocks — while preserving small constants (`dense<[1.0, 2.0]>`) and never touching string literals or comments.
3. **Direct Open Interception (`BufReadCmd`)**: Even running `nvim huge_dump.mlir` directly on a file `>= 5 MB` intercepts the read **before** Neovim loads raw bytes into RAM, stream-eliding weights into a safe `readonly` buffer (so `:w` can never accidentally overwrite your weights on disk).
4. **Viewport-Only Conceal & Cached SSA Navigation**: Buffers `> 1,500` lines use viewport-only incremental conceal (`WinScrolled`), `changedtick`-cached scope tables, and debounced cursor highlighting.

**Benchmark on a synthetic 2.02 GB / 90-pass dump (~22 MiB weights per pass + 11 MiB `dialect_resources`):**

| Operation | Time | Memory | Verification |
| --- | :---: | :---: | --- |
| `:MlirLens` open 2.02 GB (index 90 passes + render Pass 1 vs 2) | **2.25 s** | **15.9 MiB RSS** (142.9 MiB peak) | All 90 passes indexed |
| Switch to Pass 45 vs 46 (~1 GB offset, elide 21.3 MiB weights) | **191 ms** | 15.9 MiB RSS | `mlir-opt` parse & verify: **0 errors** |
| Direct `:edit` 55 MiB single `.mlir` (`BufReadCmd`) | **241 ms** | 142.9 MiB peak | `readonly`, `mlir-opt`: **0 errors** |

---

## Testing

```bash
nvim --headless -u NONE -l tests/run_tests.lua
```

## License

[MIT](LICENSE)
