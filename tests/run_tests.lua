-- Self-contained headless Neovim test suite for mlir-lens.nvim
-- Run from repo root:
--   nvim --headless -u NONE -l tests/run_tests.lua

local this_file = debug.getinfo(1, "S").source:gsub("^@", "")
local repo_root = vim.fs.normalize(vim.fs.dirname(vim.fs.dirname(this_file)))
local fixtures = repo_root .. "/tests/fixtures"

vim.opt.rtp:prepend(repo_root)
vim.cmd.runtime("plugin/mlir_lens.lua")

local conceal = require("mlir_lens.conceal")
local diff = require("mlir_lens.diff")
local ir_nav = require("mlir_lens.ir_nav")
local loc = require("mlir_lens.loc")
local parser = require("mlir_lens.parser")
local stream = require("mlir_lens.stream")
local mlir_lens = require("mlir_lens")
local ui = require("mlir_lens.ui")

local passed = 0
local failed = 0

local function assert_eq(actual, expected, msg)
  if not vim.deep_equal(actual, expected) then
    error(
      string.format(
        "%s\n  expected: %s\n  actual:   %s",
        msg or "assert_eq failed",
        vim.inspect(expected),
        vim.inspect(actual)
      )
    )
  end
end

local function assert_true(cond, msg)
  if not cond then
    error(msg or "assert_true failed")
  end
end

local function test(name, fn)
  local ok, err = pcall(fn)
  if ok then
    passed = passed + 1
    print("PASS: " .. name)
  else
    failed = failed + 1
    print("FAIL: " .. name .. "\n  " .. tostring(err))
  end
end

local function render_concealed(line, opts)
  local spans = conceal.find_clutter_spans(line, opts)
  local out = {}
  local cur = 1
  for _, sp in ipairs(spans) do
    local s1 = sp.start_col0 + 1
    local e1 = sp.end_col0
    if s1 > cur then
      out[#out + 1] = line:sub(cur, s1 - 1)
    end
    out[#out + 1] = sp.conceal
    cur = e1 + 1
  end
  if cur <= #line then
    out[#out + 1] = line:sub(cur)
  end
  return table.concat(out)
end

test("loc: find_locs_in_line ignores alloc(), strings, and comments", function()
  local line = '    %alloc = memref.alloc() {tag = "loc(#fake)"} : memref<4xf32> loc(#loc3) // loc(#comment)'
  local matches = loc.find_locs_in_line(line)
  assert_eq(#matches, 1)
  assert_eq(matches[1].body, "#loc3")
end)

test("loc: recursive expansion of fused, callsite, NameLoc, and unknown filtering", function()
  local alias = {
    ["#loc1"] = '"/src/model.py":10:4',
    ["#loc2"] = '"/src/model.py":12:8',
    ["#loc3"] = "unknown",
    ["#loc4"] = 'fused<my_meta>[#loc1, "relu"(#loc2), #loc3]',
    ["#loc5"] = "callsite(#loc4 at #loc1)",
  }
  assert_eq(loc.expand_loc_body("#loc5", alias), { "/src/model.py:10:4", "/src/model.py:12:8" })
  assert_eq(loc.expand_loc_body("#loc3", alias), {})
end)

test("conceal: hides properties <{...}>, attr dicts {...}, func/paren/return types, and locs", function()
  local buf_cast =
    '    %0:2 = "demo.buffer_cast"(%arg0) <{distribute_attr = #demo.dp<DP = 2 : 0, 1>}> : (tensor<2x128xf32>) -> (tensor<1x128xf32>, tensor<1x128xf32>)'
  assert_eq(render_concealed(buf_cast), '    %0:2 = "demo.buffer_cast"(%arg0) <{…}> : …')

  local func_hdr =
    '  func.func @main(%arg0: !demo.tensor<2x128xf32,0> loc("/a/b.mlir":7:19)) -> !demo.tensor<2x128xf32,0> attributes {dp_attr = #demo.dp<DP = 2 : 0, 1>, host_func} {'
  assert_eq(
    render_concealed(func_hdr, { hide_locs = true }),
    "  func.func @main(%arg0: …) -> … attributes {…} {"
  )

  local softmax =
    "      %22 = linalg.softmax dimension(1) ins(%20 : tensor<1x128xf32>) outs(%21 : tensor<1x128xf32>) -> tensor<1x128xf32> loc(#loc3)"
  assert_eq(
    render_concealed(softmax, { hide_locs = true }),
    "      %22 = linalg.softmax dimension(1) ins(%20 : …) outs(%21 : …) -> …"
  )

  local short_const = "    %c0_i64 = arith.constant 0 : i64"
  assert_eq(render_concealed(short_const), short_const)
end)

test("ir_nav: scope-aware SSA def/use highlighting isolates duplicate %19 across funcs", function()
  local lines = {
    "module @Demo {",
    "  func.func @f1(%arg0: f32) -> f32 {",
    "    %19 = arith.addf %arg0, %arg0 : f32",
    "    %20 = arith.mulf %19, %19 : f32",
    "    return %20 : f32",
    "  }",
    "  func.func @f2(%arg0: f32) -> f32 {",
    "    %19 = arith.subf %arg0, %arg0 : f32",
    "    return %19 : f32",
    "  }",
    "}",
  }
  local tok = ir_nav.token_at_cursor(lines[4], 21)
  assert_true(tok ~= nil and tok.token == "%19" and tok.kind == "ssa")
  local occs = ir_nav.find_all_occurrences(lines, 4, tok)
  assert_eq(#occs, 3)
  assert_eq(occs[1].lnum, 3)
  assert_eq(occs[1].is_def, true)
end)

test("ir_nav: forward and backward dataflow slices keep only connected chain", function()
  local lines = {
    "  func.func @main(%arg0: i64) -> i64 {",
    "    %0 = arith.constant 1 : i64",
    "    %1 = arith.constant 2 : i64",
    "    %unrelated = arith.addi %1, %1 : i64",
    "    %2 = arith.addi %arg0, %0 : i64",
    "    %3 = arith.muli %2, %0 : i64",
    "    return %3 : i64",
    "  }",
  }
  local bwd = ir_nav.compute_slice(lines, 6, "backward", "%3")
  assert_true(bwd.keep_lines[1] and bwd.keep_lines[2] and bwd.keep_lines[5] and bwd.keep_lines[6])
  assert_true(not bwd.keep_lines[3] and not bwd.keep_lines[4])

  local fwd = ir_nav.compute_slice(lines, 5, "forward", "%2")
  assert_true(fwd.keep_lines[5] and fwd.keep_lines[6] and fwd.keep_lines[7])
  assert_true(not fwd.keep_lines[3] and not fwd.keep_lines[4])
end)

test("diff: SSA-normalized diff & debug-free map_line_across on fixture dump", function()
  local data, err = parser.load(fixtures .. "/after_all.mlir")
  assert_true(data ~= nil, "failed to load fixture after_all.mlir: " .. tostring(err))
  assert_eq(#data.passes, 3)
  assert_eq(data.passes[2].added, 0)
  assert_eq(data.passes[2].removed, 2)
  assert_eq(data.passes[3].changed, false, "pass 3 is unchanged")

  local a1 = parser.ensure_analysis(data.passes[1], data).clean_lines
  local a2 = parser.ensure_analysis(data.passes[2], data).clean_lines
  local res = diff.compute_hunks(a1, a2)
  local m_same = diff.map_line_across(res.hunks, "left", 8, #a1, #a2)
  assert_eq(m_same.kind, "same")
  assert_eq(m_same.dst_lines, { 6 })

  local m_del = diff.map_line_across(res.hunks, "left", 6, #a1, #a2)
  assert_eq(m_del.kind, "deleted")
  assert_eq(m_del.dst_lines, {})
end)

test("parser: loads tree-dir in true numeric execution order", function()
  local data, err = parser.load(fixtures .. "/tree_dir")
  assert_true(data ~= nil, "failed to load fixture tree_dir: " .. tostring(err))
  assert_eq(data.kind, "dir")
  assert_eq(#data.passes, 4)
  assert_eq(data.passes[1].name, "apply-distribute-transform")
  assert_eq(data.passes[2].name, "canonicalize")
  assert_eq(data.passes[3].name, "device-region-fusion")
  assert_eq(data.passes[4].name, "eliminate-buffercast")
end)

test("parser + loc: debuginfo fixture traces linalg.generic -> affine.for across #loc renumbering", function()
  local data, err = parser.load(fixtures .. "/after_all_debug.mlir")
  assert_true(data ~= nil, "failed to load debug fixture: " .. tostring(err))
  local a_before = parser.ensure_analysis(data.passes[1], data)
  local a_after = parser.ensure_analysis(data.passes[2], data)
  local linalg_lnum
  for i, line in ipairs(a_before.clean_lines) do
    if line:find("linalg%.generic") then
      linalg_lnum = i
      break
    end
  end
  assert_true(linalg_lnum ~= nil)
  local locs = loc.get_line_locs(a_before, "clean", linalg_lnum)
  assert_eq(locs, { "/workspace/model.mlir:8:10" })
  local matched = loc.find_matching_lines(a_after, "clean", locs)
  assert_true(#matched >= 5, "expected affine.for + inner ops to match")
end)

test("stream: elides large dense/dialect_resources while keeping small dense & string literals", function()
  local tmp = vim.fn.tempname() .. ".mlir"
  local big_hex = string.rep("3F800000", 100)
  local content = {
    "module {",
    "  func.func @t() -> tensor<4xf32> {",
    "    %s = arith.constant dense<[1.0, 2.0, 3.0, 4.0]> : tensor<4xf32>",
    '    %n = arith.constant {doc = "dense<' .. big_hex .. '>"} dense<"' .. big_hex .. '"> : tensor<4xf32>',
    "    return %s : tensor<4xf32>",
    "  }",
    "}",
    "{-#",
    '  dialect_resources: { builtin: { w: "0x' .. string.rep("AA", 3000) .. '" } }',
    "#-}",
  }
  vim.fn.writefile(content, tmp)
  local res, err = stream.read_slice_elided(tmp, 0, nil, { max_dense_bytes = 256, max_resource_bytes = 1024 })
  pcall(vim.uv.fs_unlink, tmp)
  assert_true(res ~= nil, "stream read failed: " .. tostring(err))
  local out = table.concat(res.lines, "\n")
  assert_true(out:find("dense<%[1%.0, 2%.0, 3%.0, 4%.0%]>") ~= nil)
  assert_true(out:find('doc = "dense<' .. big_hex .. '>"', 1, true) ~= nil)
  assert_true(out:find("dense_resource<__elided__>", 1, true) ~= nil)
  assert_true(out:find("elided dialect_resources", 1, true) ~= nil)
  assert_eq(res.elided_count, 2)
end)

test("ui: viewer opens cleanly with zero stray listed buffers, sidebar toggle, buffer-local <leader>m*, cache cleanup", function()
  local function count_listed()
    local c = 0
    for _, b in ipairs(vim.api.nvim_list_bufs()) do
      if vim.api.nvim_buf_is_valid(b) and vim.bo[b].buflisted then
        c = c + 1
      end
    end
    return c
  end

  local listed_before = count_listed()
  local tmp_cache = vim.fn.tempname() .. "_cache"
  mlir_lens.setup({
    sidebar_width = 36,
    cache_dir = tmp_cache,
    keymaps = { viewer = { toggle_clean = "Z" } },
  })
  local session = mlir_lens.open(fixtures .. "/after_all.mlir")
  assert_true(session ~= nil)
  assert_eq(session.diff_mode, "ssa")
  assert_eq(count_listed(), listed_before, "must not add stray listed buffers")

  -- Sidebar toggle
  assert_true(vim.api.nvim_win_is_valid(session.sidebar_win))
  mlir_lens.toggle_sidebar()
  assert_eq(session.sidebar_win, nil)
  mlir_lens.toggle_sidebar()
  assert_true(session.sidebar_win ~= nil and vim.api.nvim_win_is_valid(session.sidebar_win))

  -- Verify zero unrequested keymaps when `keymaps = false` or custom keymaps
  assert_eq(vim.fn.maparg("tt", "n", false, true), {})
  local buf_maps = vim.api.nvim_buf_get_keymap(session.left_buf, "n")
  local has_custom_clean = false
  for _, m in ipairs(buf_maps) do
    if m.lhs == "Z" and m.desc and m.desc:find("toggle clean conceal") then
      has_custom_clean = true
    end
  end
  assert_true(has_custom_clean, "user-configured custom keymap should be bound")

  -- Verify debug-free cursor mapping on line 8 -> line 6
  vim.api.nvim_set_current_win(session.left_win)
  vim.api.nvim_win_set_cursor(session.left_win, { 8, 5 })
  vim.api.nvim_exec_autocmds("CursorMoved", { buffer = session.left_buf })
  assert_true(session.last_match ~= nil)
  assert_eq(session.last_match.dst_lines, { 6 })

  local cache_dir = session.cache_dir
  mlir_lens.close()
  assert_true(mlir_lens.get_session() == nil)
  assert_eq(vim.fn.isdirectory(cache_dir), 0)
  pcall(vim.uv.fs_rmdir, tmp_cache)
end)

print(string.format("\nSummary: %d passed, %d failed", passed, failed))
if failed > 0 then
  vim.cmd("cq 1")
end
