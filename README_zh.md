# mlir-lens.nvim

[![Tests](https://github.com/Xtscat/mlir-lens.nvim/actions/workflows/test.yml/badge.svg)](https://github.com/Xtscat/mlir-lens.nvim/actions/workflows/test.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)

[English](README.md) | 简体中文

一个轻量、零外部依赖的 Neovim 插件，专为解决 MLIR 工程师日常的三大痛点而设计：**阅读杂乱的 MLIR IR**、**对比两个 Pass 之间的真实变化**、以及**无需改编译脚本直接秒开 1~2 GB 带权重的超大 IR Dump**。

---

## 核心特性

* **Pass 列表导航 + 抗 SSA 编号漂移 Diff（`diff:ssa`）**
  * 同时支持单文件 `--mlir-print-ir-after-all` / `--mlir-print-ir-before-all`、`--mlir-print-ir-tree-dir` 目录（按真实数字执行顺序排序，完美兼容 `0_0_`、`1_1_` 等嵌套 Pass）以及单个 `.mlir` 文件。
  * 默认 `diff:ssa` 模式自动忽略机械性的 SSA 编号顺延（`%7 -> %3`、`%alloc_6 -> %alloc_8`、`%c0_i64_2 -> %c0_i64`）与块标签重编号（`^bb0 -> ^bb1`），**同时在 buffer 中保留 100% 合法的原始 MLIR 文本**，让 `mlir-lsp-server` 无缝工作。
  * 在独立 Tabpage 中打开，**0 多余空 buffer 污染 bufferline**，左侧 Pass 列表支持按需隐藏/展开。
* **全维度 IR 降噪**
  * 自动将冗长的 Op 属性块 `<{...}>`（`<{…}>`）、单行属性字典 `{...}`（`{…}`）、Op 尾部类型签名 ` : ...`（` : …`）、函数/Op 返回类型 `-> ...`、括号内操作数长类型以及 `loc(...)` 隐藏收起，同时保留 `: i64`、`: f32` 等超短标量类型。
  * 采用 `concealcursor = ""`：**光标移到哪一行，那一行的完整类型与属性立刻自动展开**；光标移走又自动收起。
* **不依赖 LSP 的 IR 阅读增强（通吃自定义方言）**
  * **作用域感知 SSA / Symbol 下划线高亮**：光标停在 `%val`、`#attr`、`!type`、`@sym`、`^bb` 上时，严格在当前 `func.func` / kernel 作用域内给所有 Use 加下划线、给 Def 加粗淡底色区分（绝不跨函数混标 `%0`）。
  * **Def / Use 跳转**：即使没有自定义方言的 LSP 也能准确跳转。
  * **正向 / 反向数据流切片**：递归追踪下游消费者或上游生产者链，将同函数内无关的几十上百行 IR 一键压暗变灰。
* **跨 Pass Op 演化追踪**
  * **不加 `--mlir-print-debuginfo` 也能开箱即用**：默认利用 `diff:ssa` 的行对齐与 Hunk 映射精准跳转对侧对应 Op 或弹窗对比；若 dump 带有 debuginfo，则自动展开 `#loc` / `fused[...]` / `callsite(...)` 辅助跨 Pass 追踪。
* **1~2 GB 超大文件流式读取 & 自动裁权重（纯 Neovim / Lua 实现）**
  * 基于 `libuv` 分块流式扫描建索引（`O(1)` 内存），按需加载 Pass 时在内存中流式将巨型 `dense<...>` / `sparse<...>` / `{-# dialect_resources ... #-}` 权重裁剪为标准合法的 `dense_resource<__elided__>`。

---

## 环境要求

* Neovim `>= 0.10`（已在 Neovim `0.10`~`0.13` 测试）
* 零外部插件、零外部命令行工具依赖

---

## 安装

### [lazy.nvim](https://github.com/folke/lazy.nvim)

```lua
{
  "Xtscat/mlir-lens.nvim",
  ft = { "mlir" },
  cmd = { "MlirLens", "MlirLensClose", "MlirLensReload", "MlirLensToggleSidebar" },
  opts = {},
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

### Neovim `vim.pack`（0.12+）

```lua
vim.pack.add({ "https://github.com/Xtscat/mlir-lens.nvim" })
require("mlir_lens").setup()
```

### 本地开发 / 项目 `.nvim.lua`

```lua
vim.opt.rtp:prepend("/path/to/mlir-lens.nvim")
vim.cmd.runtime("plugin/mlir_lens.lua")
require("mlir_lens").setup()
```

---

## 命令与 Lua Actions

所有功能都暴露为 Neovim 用户命令和 `require("mlir_lens").actions.*` Lua 函数，你可以直接通过命令调用，或按自己的习惯绑定到任意快捷键。

### 命令

| 命令 | 说明 |
| --- | --- |
| `:MlirLens [path]` | 打开 `--mlir-print-ir-after-all` 单文件、`--mlir-print-ir-tree-dir` 目录，或单个 `.mlir` 文件（省略时自动检测当前 dump buffer 或 `./ir_dumps`） |
| `:MlirLensClose` | 关闭查看器 Tab 并清理临时缓存文件 |
| `:MlirLensReload` | 从磁盘热重载最新 dump，保持当前选中的 Pass |
| `:MlirLensToggleSidebar` | 隐藏或展开左侧 Pass 列表栏 |
| `:MlirLensToggleClean` | 开关 IR 降噪（隐藏长类型、属性 `<{...}>`/`{...}`、`loc(...)`） |
| `:MlirLensCycleDiff` | 循环切换 Diff 模式（`ssa` / `raw` / `off`） |
| `:MlirLensSliceForward` | 开关正向（向下）SSA 数据流切片 |
| `:MlirLensSliceBackward` | 开关反向（向上）SSA 数据流切片 |
| `:MlirLensClearSlice` | 清除当前激活的数据流切片 |
| `:MlirLensGotoDef` | 跳转到同作用域内 SSA / `#attr` / `@sym` / `^bb` 的定义处 |
| `:MlirLensPeek` | 弹出聚焦的 Before / After Op 演化对照浮窗 |

### Lua Actions（`require("mlir_lens").actions`）

| Action | 适用范围 | 说明 |
| --- | --- | --- |
| `toggle_clean()` | 通用 | 开关降噪（类型、属性、`loc`）；光标行自动展开 |
| `slice_forward()` | 通用 | 正向（向下）数据流切片 |
| `slice_backward()` | 通用 | 反向（向上）数据流切片 |
| `clear_slice()` | 通用 | 清除数据流切片 |
| `goto_def()` | 通用 | 跳转到同作用域内 SSA / Symbol 定义 |
| `next_use()` / `prev_use()` | 通用 | 在同作用域内所有出现处间跳转 |
| `next_hunk()` / `prev_hunk()` | 查看器 | 跳转到下一个 / 上一个结构化 Diff Hunk |
| `next_pass()` / `prev_pass()` | 查看器 | 步进到下一组 / 上一组 Pass |
| `jump_match()` | 查看器 | 跳转到对侧对应的 Op 或 Hunk |
| `next_match()` / `prev_match()` | 查看器 | 在对侧匹配的多个 Op 间循环 |
| `peek_evolution()` | 查看器 | 弹出 Before / After Op 演化对照浮窗 |
| `cycle_diff()` | 查看器 | 循环切换 Diff 模式（`ssa` / `raw` / `off`） |
| `toggle_opposite_hl()` | 查看器 | 开关对侧整行高亮 |
| `toggle_loc_mode()` | 查看器 | 切换 `clean` / `raw` loc 模式 |
| `toggle_sidebar()` | 查看器 | 隐藏 / 展开左侧 Pass 列表 |
| `reload()` / `close()` | 查看器 | 热重载 / 关闭查看器 Tab |

---

## 自定义快捷键

按键绑定完全是私人习惯。**默认情况下，`mlir-lens.nvim` 不会在普通 `*.mlir` buffer 中添加任何按键映射**，仅在插件自身的只读查看器面板里绑定了最基础的导航键（Sidebar 的 `<CR>`/`a`/`f`/`r`/`q`，查看器窗格的 `<Esc>`/`q`）。

你可以：
* 传入 `keymaps = false` 彻底关闭所有内置映射，完全通过自己的 `vim.keymap.set` 或 `lazy.nvim` `keys` 绑定 `require("mlir_lens").actions.*`；或者
* 在 `setup({ keymaps = { sidebar = ..., viewer = ..., standalone = ... } })` 中按需为任意 action 指定自己顺手的键位（任意一项设为 `false` 即可禁用）。

以下**仅作配置格式参考示例**，请按个人习惯自由替换按键：

```lua
require("mlir_lens").setup({
  keymaps = {
    -- 左侧 Pass 列表面板内的 buffer-local 键位
    sidebar = {
      select = "<CR>",
      pin_base = "a",
      filter_unchanged = "f",
      cycle_diff = "<leader>md",
      toggle_clean = "<leader>mc",
      toggle_opposite_hl = "<leader>mo",
      toggle_loc_mode = "<leader>ml",
      toggle_sidebar = "<leader>mp",
      reload = "r",
      close = "q",
    },
    -- `:MlirLens` 左右对比窗格内的 buffer-local 键位
    viewer = {
      toggle_clean = "<leader>mc",
      slice_forward = "<leader>ms",
      slice_backward = "<leader>mS",
      clear_slice = "<Esc>",
      goto_def = "gD",
      next_use = "]u",
      prev_use = "[u",
      next_hunk = "]c",
      prev_hunk = "[c",
      next_pass = "]p",
      prev_pass = "[p",
      jump_match = "gl",
      next_match = "]l",
      prev_match = "[l",
      peek_evolution = "gp",
      cycle_diff = "<leader>md",
      toggle_opposite_hl = "<leader>mo",
      toggle_loc_mode = "<leader>ml",
      toggle_sidebar = "<leader>mp",
      reload = "<leader>mr",
      close = "q",
    },
    -- 直接打开普通 `*.mlir` 文件时的 buffer-local 键位（默认为空表 `{}`）
    standalone = {
      toggle_clean = "<leader>mc",
      slice_forward = "<leader>ms",
      slice_backward = "<leader>mS",
      clear_slice = "<Esc>",
      goto_def = "gD",
      next_use = "]u",
      prev_use = "[u",
    },
  },
})
```

---

## 配置项

```lua
require("mlir_lens").setup({
  sidebar_width = 40,
  default_mode = "clean",             -- "clean"（剥离 loc 噪声）| "raw"（保留原文 + conceal）
  raw_conceal = true,                 -- raw 模式下是否用 conceal 隐藏 loc(...)
  hide_types = true,                  -- 查看器内默认开启类型与属性降噪
  type_min_len = 12,                  -- 低于该长度的短标量类型（`: i64`, `: f32`）不隐藏
  attr_min_len = 12,                  -- `<{...}>` / `{...}` 内容达到该长度才隐藏
  diff_mode = "ssa",                  -- "ssa"（抗漂移）| "raw"（原生 vimdiff）| "off"
  max_loc_signs = 20,                 -- 单个粗粒度 loc 对侧超过 N 行时不刷满屏符号
  max_diff_lines = 50000,             -- 大文件熔断保护：单 Pass 超过 N 行时跳过自动 ssa-diff
  hide_unchanged = false,
  attach_mlir_files = true,           -- 为单独打开的 `*.mlir` 文件启用无侵入的 SSA 光标下划线

  -- 1~2 GB 超大文件流式处理与权重裁剪
  auto_elide_big_mlir = true,         -- 通过 BufReadCmd 拦截直接打开的超大 `*.mlir`
  bigfile_bytes = 5 * 1024 * 1024,    -- 直接打开 `*.mlir` 自动流式裁权重的体积阈值（5 MB）
  eager_diff_limit = 5 * 1024 * 1024, -- 超过 5 MB 时 `:MlirLens` 自动启用懒加载流式模式
  max_dense_bytes = 256,              -- 超过 N 字节的 `dense<...>` / `sparse<...>` 自动裁剪
  max_resource_bytes = 4096,          -- 超过 N 字节的 `{-# dialect_resources ... #-}` 自动裁剪
  lru_max = 6,                        -- 懒加载模式下 Lua 内存中最多常驻的 Pass 数量
  cache_dir = nil,                    -- nil => `<dump_dir>/.mlir_lens_cache`（确保命中项目 LSP root_dir）

  -- 设为 `false` 可彻底关闭所有内置键位
  keymaps = { ... },
})
```

---

## LSP 配置指南（上游通用 LSP vs 项目自定义方言 LSP）

`mlir-lens.nvim` 会把当前查看的 Pass 快照落盘为干净合法的 `.mlir` 缓存文件（位于 `<dump_dir>/.mlir_lens_cache/s_<pid>/`，退出查看器自动清理），并设置 `filetype=mlir`。因此只要你配置好 MLIR LSP，每个 Pass 都会**零代码自动挂载 LSP**，获得完整的 `K` Hover、`gd`/`gr` 跳转与实时 Verifier 诊断。

### 方式一：使用上游通用的 `mlir-lsp-server`

如果你的 IR 只包含上游标准方言（`func`、`arith`、`linalg`、`memref`、`affine`、`scf`、`tensor`、`vector`、`llvm` 等），直接指向 LLVM/MLIR 编译出的 `mlir-lsp-server` 即可（Neovim 0.11+ 原生配置）：

```lua
vim.lsp.config("mlir_lsp_server", {
  cmd = { "/path/to/llvm-build/bin/mlir-lsp-server", "--log=error" },
  filetypes = { "mlir" },
  root_markers = { ".git", "CMakeLists.txt" },
})
vim.lsp.enable("mlir_lsp_server")
```

### 方式二：为带自定义方言（Out-of-Tree Dialect）的项目编译专属 LSP

上游原版 `mlir-lsp-server` **不认识自定义方言**，打开私有方言 IR 时会报 `Dialect '<my_dialect>' not found`。由于 MLIR 要求方言的解析器与校验器在编译期注册进 `DialectRegistry`，最标准的做法是在自己项目里编一个十几行 C++ 的薄壳二进制：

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
  // 如果有自定义的 Dialect / Transform Extension，也一并在这里注册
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

然后在项目根目录的 `.nvim.lua`（需开启 `vim.o.exrc = true` 并 `:trust`）里优先指向自己编出的二进制，找不到时回退到上游 `mlir-lsp-server`：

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

> **踩坑提醒 — 千万不要在自定义方言里往 `stdout` 打日志！**
> `MlirLspServerMain` 直接通过 `llvm::outs()`（即 `stdout`）收发 LSP 的 JSON-RPC 消息。如果你的自定义方言在 `initialize()`、`~MyDialect()` 或 `registerOps()` 里用 `llvm::outs()` 打印调试信息，会直接破坏 JSON-RPC 协议流导致 LSP 连接崩溃。请务必改为 `llvm::errs()` 或 `LLVM_DEBUG(...)`。

---

## 大文件（1~2 GB）与权重处理指南

实际编译器 dump 出来的 IR 文件经常高达 1~2 GB（例如 90 个 Pass 拼在一起），绝大部分体积都是内联打印出来的权重常量（`dense<...>`、`dense<"0x...">`、`dialect_resources`）。你可以从 **MLIR Dump 源头** 或 **纯 Neovim 插件侧** 两种方式解决：

### 方式一：Dump 时通过 MLIR 参数从源头省略权重（推荐，如果你能改编译命令）

加上 `--mlir-elide-elementsattrs-if-larger` 和 `--mlir-print-ir-after-change` 通常可以直接把 2 GB 压缩到几 MB：

```bash
# 单文件 dump
mlir-opt input.mlir --pass-pipeline="..." \
  --mlir-print-ir-after-all \
  --mlir-print-ir-after-change \
  --mlir-print-ir-module-scope \
  --mlir-elide-elementsattrs-if-larger=10 \
  --mlir-disable-threading \
  -o /dev/null 2> after_all.mlir

# 或按 Pass 拆目录 dump
mlir-opt input.mlir --pass-pipeline="..." \
  --mlir-print-ir-after-all \
  --mlir-print-ir-after-change \
  --mlir-print-ir-tree-dir=./ir_dumps \
  --mlir-elide-elementsattrs-if-larger=10 \
  --mlir-disable-threading
```

*（可选：如需借助 `#loc` 跨 Pass 追踪 1-to-N lowering / N-to-1 fusion，可额外加上 `--mlir-print-debuginfo`；不加也完全不影响正常使用。）*

### 方式二：纯 Neovim 插件侧自动流式裁剪（适用于生产脚本无法加参数的场景）

实际工作环境里的 dump 脚本往往不能随便改参数，dump 出来的就是完整的 1~2 GB 含权重文件。`mlir-lens.nvim` **完全不依赖 MLIR 工具链**，纯靠 Neovim 内置 Lua + `libuv` 解决：

1. **O(1) 内存流式索引**：超过 `eager_diff_limit`（默认 5 MB）的文件，用 4 MB 分块流式扫描，只记录每个 Pass 的 `[byte_start, byte_end]`，绝不把 2 GB 读进内存。Sidebar 先显示每个 Pass 的原始大小（如 `22.4M`），点开哪对 Pass 再懒加载并回填精确 `+N -M`，同时通过有界 LRU（默认最多常驻 6 个 Pass）控制内存上限。
2. **跨块流式权重裁剪**：读取单个 Pass 时，用 1 MB 分块跨 chunk 状态机实时跳过超长的 `dense<...>` / `sparse<...>`（默认 `> 256 B`），直接替换为 MLIR 原生合法语法 **`dense_resource<__elided__>`**，同时跳过超大的 `{-# dialect_resources ... #-}` 块——小常量（如 `dense<[1.0, 2.0]>`）、字符串字面量与注释全部完好保留，裁剪后的文件 `mlir-opt` 与 LSP 均可 0 报错解析。
3. **直接 `nvim huge.mlir` 自动拦截（`BufReadCmd`）**：直接用 Neovim 打开 `>= 5 MB` 的 `.mlir` 文件时，插件会在 Neovim 将原文件读进内存之前抢先拦截，流式裁掉权重后以**只读（`readonly`）**方式秒开，既防卡死又避免误保存覆盖磁盘上的真实权重。
4. **视口级 Conceal + 缓存防抖**：超过 1,500 行的 buffer 自动启用视口级增量 conceal（仅渲染可见屏幕 ±80 行），SSA 作用域表按 `changedtick` 缓存并带光标防抖。

**2.02 GB / 90-Pass 实测表现（每 Pass 含 ~22 MiB 权重 + 尾部 11 MiB `dialect_resources`）：**

| 测试场景 | 耗时 | 内存占用 | 验证 |
| --- | :---: | :---: | --- |
| `:MlirLens` 打开 2.02 GB（索引 90 Pass + 渲染 Pass 1 vs 2） | **2.25 s** | **常驻 RSS 15.9 MiB**（峰值 142.9 MiB） | 90 Pass 精确索引 |
| 切到 1 GB 偏移处 Pass 45 vs 46（裁剪 21.3 MiB 权重） | **191 ms** | RSS 15.9 MiB | `mlir-opt` 校验 **0 errors** |
| 直接 `:edit` 打开 55 MiB 单文件 `.mlir`（`BufReadCmd`） | **241 ms** | 峰值 142.9 MiB | 自动 `readonly`，`mlir-opt` **0 errors** |

---

## 运行测试

```bash
nvim --headless -u NONE -l tests/run_tests.lua
```

## License

[MIT](LICENSE)
