-- Comprehensive MLIR visual decluttering via Neovim extmark conceal:
--   1. Op properties `<{...}>` -> `<{…}>`
--   2. Single-line attribute dicts `{...}` / `attributes {...}` -> `{…}`
--   3. Top-level trailing op type signatures ` : ...` -> ` : …`
--   4. Return types `-> <long type>` -> `-> …`
--   5. Parenthesized long types `(%arg0: <long type>)`, `ins(%0 : <long type>)` -> `: …`
--   6. Inline/trailing `loc(...)` spans -> hidden (in raw mode or standalone `.mlir` files)
--   7. Automatic folding of `#loc... = loc(...)` blocks
--
-- Uses `concealcursor = ""` so the line under the cursor always auto-expands in full!

local loc = require("mlir_lens.loc")

local M = {}

local NS_LOC = vim.api.nvim_create_namespace("mlir_lens_conceal")
local NS_CLUTTER = vim.api.nvim_create_namespace("mlir_lens_type_conceal")
local VIEWPORT_AUGROUP = vim.api.nvim_create_augroup("MlirLensViewportConceal", { clear = true })

local VIEWPORT_THRESHOLD = 1500 -- buffers larger than this use viewport-only incremental conceal
local VIEWPORT_PAD = 80

-- Active viewport conceal config per buffer: bufnr -> cfg
local viewport_state = {}

--- Clear raw `loc(...)` conceal extmarks in `bufnr`.
---@param bufnr integer
function M.clear(bufnr)
  if bufnr and vim.api.nvim_buf_is_valid(bufnr) then
    vim.api.nvim_buf_clear_namespace(bufnr, NS_LOC, 0, -1)
  end
end

--- Clear clutter (types + attributes) conceal extmarks in `bufnr`.
---@param bufnr integer
function M.clear_types(bufnr)
  viewport_state[bufnr] = nil
  if bufnr and vim.api.nvim_buf_is_valid(bufnr) then
    vim.api.nvim_clear_autocmds({ group = VIEWPORT_AUGROUP, buffer = bufnr })
    vim.api.nvim_buf_clear_namespace(bufnr, NS_CLUTTER, 0, -1)
  end
end

--- Find matching closing delimiter starting from 1-based `open_idx`, skipping strings.
---@param s string
---@param open_idx integer
---@param open_b integer
---@param close_b integer
---@param limit integer
---@return integer|nil
local function find_matching(s, open_idx, open_b, close_b, limit)
  local depth = 0
  local in_str = false
  local i = open_idx
  while i <= limit do
    local b = s:byte(i)
    if in_str then
      if b == 92 then
        i = i + 2
      elseif b == 34 then
        in_str = false
        i = i + 1
      else
        i = i + 1
      end
    else
      if b == 34 then
        in_str = true
      elseif b == open_b then
        depth = depth + 1
      elseif b == close_b then
        depth = depth - 1
        if depth == 0 then
          return i
        end
      end
      i = i + 1
    end
  end
  return nil
end

--- Find code end index on a line (before `//` line comment, ignoring strings).
---@param line string
---@return integer
local function find_code_end(line)
  local in_str = false
  local i, n = 1, #line
  while i <= n do
    local b = line:byte(i)
    if in_str then
      if b == 92 then
        i = i + 2
      elseif b == 34 then
        in_str = false
        i = i + 1
      else
        i = i + 1
      end
    else
      if b == 34 then
        in_str = true
        i = i + 1
      elseif b == 47 and i < n and line:byte(i + 1) == 47 then
        return i - 1
      else
        i = i + 1
      end
    end
  end
  return n
end

--- Trim whitespace bounds `[s, e]` (1-based inclusive).
---@param line string
---@param s integer
---@param e integer
---@return integer, integer
local function trim_bounds(line, s, e)
  while s <= e and line:byte(s) == 32 do
    s = s + 1
  end
  while e >= s and line:byte(e) == 32 do
    e = e - 1
  end
  return s, e
end

--- Check if a single-line `{...}` body looks like an MLIR attribute dictionary
--- (not a control-flow region body).
---@param inner string
---@return boolean
local function looks_like_attr_dict(inner)
  local t = vim.trim(inner)
  if t == "" then
    return false
  end
  -- Attribute dicts contain `key = val` or simple flag attributes like `host_func, device_kernel`
  -- and do not contain statements like `return` or `=` preceded by `%ssa`.
  if t:match("^%%") then
    return false
  end
  return t:find("=", 1, true) ~= nil or t:match("^[%a_][%w_$.%s,]*$") ~= nil
end

--- Scan a single MLIR line and return non-overlapping conceal spans for verbose metadata:
---   • `<{...}>` op properties (inner -> `…`)
---   • `{...}` single-line attribute dicts (inner -> `…`)
---   • top-level trailing ` : <type>` (type -> `…`)
---   • top-level `-> <type>` (type -> `…`)
---   • parenthesized `(%x: <long type>)` / `ins(%x : <long type>)` (type -> `…`)
---   • optionally `loc(...)` spans (`""`)
---
--- Each span: `{ start_col0, end_col0, conceal_char }` (0-based, end exclusive).
---@param line string
---@param opts table|nil { min_type_len = 12, min_attr_len = 12, hide_locs = false }
---@return table[]
function M.find_clutter_spans(line, opts)
  opts = opts or {}
  local min_type_len = opts.min_type_len or 12
  local min_attr_len = opts.min_attr_len or 12
  local hide_locs = opts.hide_locs == true

  -- Never touch comments or top-level alias definitions (`#map = ...`, `#loc = ...`, `!alias = ...`)
  if line:match("^%s*//") or line:match("^%s*#") or line:match("^%s*!") then
    return {}
  end

  local code_end = find_code_end(line)
  local spans = {}

  local function add_span(s1, e1, ch)
    if s1 and e1 and e1 >= s1 then
      table.insert(spans, {
        start_col0 = s1 - 1,
        end_col0 = e1,
        conceal = ch,
      })
    end
  end

  -- 1. Optional `loc(...)` spans (especially useful in standalone `.mlir` files with debuginfo)
  local loc_ranges = {}
  local loc_matches = loc.find_locs_in_line(line)
  for _, m in ipairs(loc_matches) do
    local s1 = m.start_col
    if s1 > 1 and line:byte(s1 - 1) == 32 then
      s1 = s1 - 1
    end
    table.insert(loc_ranges, { s1, m.end_col })
    if hide_locs then
      add_span(s1, m.end_col, "")
    end
  end

  local function inside_loc(pos)
    for _, r in ipairs(loc_ranges) do
      if pos >= r[1] and pos <= r[2] then
        return true
      end
    end
    return false
  end

  -- 2. Single-pass depth-aware scan for properties `<{...}>`, attr dicts `{...}`,
  --    top-level ` : <type>`, top-level `-> <type>`, and parenthesized `: <type>`
  local depth_p, depth_b, depth_c, depth_a = 0, 0, 0, 0
  local in_str = false
  local is_func_hdr = line:match("^%s*[%a_]+%.func%s") ~= nil
  local is_bb_hdr = line:match("^%s*%^bb") ~= nil
  local i = 1

  while i <= code_end do
    local b = line:byte(i)
    if in_str then
      if b == 92 then
        i = i + 2
      elseif b == 34 then
        in_str = false
        i = i + 1
      else
        i = i + 1
      end
    elseif inside_loc(i) then
      i = i + 1
    else
      if b == 34 then
        in_str = true
        i = i + 1

      -- 2a. Op properties `<{ ... }>` at top level
      elseif
        depth_p == 0
        and depth_b == 0
        and depth_c == 0
        and depth_a == 0
        and b == 60
        and i < code_end
        and line:byte(i + 1) == 123
      then
        local close_c = find_matching(line, i + 1, 123, 125, code_end)
        if close_c and close_c < code_end and line:byte(close_c + 1) == 62 then
          local inner_s, inner_e = i + 2, close_c - 1
          if (inner_e - inner_s + 1) >= min_attr_len then
            add_span(inner_s, inner_e, "…")
          end
          i = close_c + 2
        else
          depth_a = depth_a + 1
          i = i + 1
        end

      -- 2b. Single-line attribute dictionary `{ ... }` at depth 0 (or inside func arg list)
      elseif b == 123 and depth_c == 0 and depth_b == 0 and depth_a == 0 then
        local close_c = find_matching(line, i, 123, 125, code_end)
        if close_c then
          local inner = line:sub(i + 1, close_c - 1)
          if looks_like_attr_dict(inner) and #inner >= min_attr_len then
            add_span(i + 1, close_c - 1, "…")
          end
          i = close_c + 1
        else
          -- Unclosed `{` opens a multi-line region; do not touch
          depth_c = depth_c + 1
          i = i + 1
        end

      -- 2c. Top-level trailing op type signature ` : <type...>` (not on func/bb headers)
      elseif
        b == 58 -- ':'
        and depth_p == 0
        and depth_b == 0
        and depth_c == 0
        and depth_a == 0
        and not is_func_hdr
        and not is_bb_hdr
        and i > 1
        and line:byte(i - 1) == 32
      then
        -- Scan until top-level `{`, `loc(`, or code_end
        local j = i + 1
        local dp, db, dc, da = 0, 0, 0, 0
        local istr = false
        local stop = code_end
        while j <= code_end do
          local cb = line:byte(j)
          if istr then
            if cb == 92 then
              j = j + 2
            elseif cb == 34 then
              istr = false
              j = j + 1
            else
              j = j + 1
            end
          else
            if cb == 34 then
              istr = true
              j = j + 1
            elseif dp == 0 and db == 0 and dc == 0 and da == 0 and inside_loc(j) then
              stop = j - 1
              break
            elseif dp == 0 and db == 0 and dc == 0 and da == 0 and cb == 123 then
              stop = j - 1
              break
            elseif cb == 40 then
              dp = dp + 1
              j = j + 1
            elseif cb == 41 then
              dp = math.max(0, dp - 1)
              j = j + 1
            elseif cb == 91 then
              db = db + 1
              j = j + 1
            elseif cb == 93 then
              db = math.max(0, db - 1)
              j = j + 1
            elseif cb == 123 then
              dc = dc + 1
              j = j + 1
            elseif cb == 125 then
              dc = math.max(0, dc - 1)
              j = j + 1
            elseif cb == 60 then
              da = da + 1
              j = j + 1
            elseif cb == 62 then
              da = math.max(0, da - 1)
              j = j + 1
            else
              j = j + 1
            end
          end
        end
        local ts, te = trim_bounds(line, i + 1, stop)
        if (te - ts + 1) >= min_type_len then
          add_span(ts, te, "…")
        end
        i = stop + 1

      -- 2d. Top-level return type `-> <long type>` (func headers, linalg.softmax, etc.)
      elseif
        b == 45 -- '-'
        and i < code_end
        and line:byte(i + 1) == 62 -- '>'
        and depth_p == 0
        and depth_b == 0
        and depth_c == 0
        and depth_a == 0
      then
        local j = i + 2
        local dp, db, dc, da = 0, 0, 0, 0
        local istr = false
        local stop = code_end
        while j <= code_end do
          local cb = line:byte(j)
          if istr then
            if cb == 92 then
              j = j + 2
            elseif cb == 34 then
              istr = false
              j = j + 1
            else
              j = j + 1
            end
          else
            if cb == 34 then
              istr = true
              j = j + 1
            elseif dp == 0 and db == 0 and dc == 0 and da == 0 then
              if inside_loc(j) or cb == 123 then
                stop = j - 1
                break
              elseif line:sub(j, j + 10) == "attributes " or line:sub(j, j + 10) == "attributes{" then
                stop = j - 1
                break
              end
            end
            if cb == 40 then
              dp = dp + 1
            elseif cb == 41 then
              dp = math.max(0, dp - 1)
            elseif cb == 91 then
              db = db + 1
            elseif cb == 93 then
              db = math.max(0, db - 1)
            elseif cb == 123 then
              dc = dc + 1
            elseif cb == 125 then
              dc = math.max(0, dc - 1)
            elseif cb == 60 then
              da = da + 1
            elseif cb == 62 then
              da = math.max(0, da - 1)
            end
            j = j + 1
          end
        end
        local ts, te = trim_bounds(line, i + 2, stop)
        if (te - ts + 1) >= min_type_len then
          add_span(ts, te, "…")
        end
        i = stop + 1

      -- 2e. Parenthesized argument/operand types: `(%arg0: !north_star.ns_tensor<...>)`, `ins(%0 : tensor<...>)`
      elseif b == 58 and depth_p == 1 and depth_b == 0 and depth_c == 0 and depth_a == 0 then
        local j = i + 1
        local dp, db, dc, da = 0, 0, 0, 0
        local istr = false
        local stop = code_end
        while j <= code_end do
          local cb = line:byte(j)
          if istr then
            if cb == 92 then
              j = j + 2
            elseif cb == 34 then
              istr = false
              j = j + 1
            else
              j = j + 1
            end
          else
            if cb == 34 then
              istr = true
              j = j + 1
            elseif dp == 0 and db == 0 and dc == 0 and da == 0 then
              if cb == 44 or cb == 41 or cb == 123 or inside_loc(j) then
                stop = j - 1
                break
              end
            end
            if cb == 40 then
              dp = dp + 1
            elseif cb == 41 then
              dp = math.max(0, dp - 1)
            elseif cb == 91 then
              db = db + 1
            elseif cb == 93 then
              db = math.max(0, db - 1)
            elseif cb == 123 then
              dc = dc + 1
            elseif cb == 125 then
              dc = math.max(0, dc - 1)
            elseif cb == 60 then
              da = da + 1
            elseif cb == 62 then
              da = math.max(0, da - 1)
            end
            j = j + 1
          end
        end
        local ts, te = trim_bounds(line, i + 1, stop)
        if (te - ts + 1) >= min_type_len then
          add_span(ts, te, "…")
        end
        i = stop + 1

      elseif b == 40 then
        depth_p = depth_p + 1
        i = i + 1
      elseif b == 41 then
        depth_p = math.max(0, depth_p - 1)
        i = i + 1
      elseif b == 91 then
        depth_b = depth_b + 1
        i = i + 1
      elseif b == 93 then
        depth_b = math.max(0, depth_b - 1)
        i = i + 1
      elseif b == 125 then
        depth_c = math.max(0, depth_c - 1)
        i = i + 1
      elseif b == 60 then
        depth_a = depth_a + 1
        i = i + 1
      elseif b == 62 then
        depth_a = math.max(0, depth_a - 1)
        i = i + 1
      else
        i = i + 1
      end
    end
  end

  -- Sort and drop overlapping/nested spans so Neovim extmarks never collide
  table.sort(spans, function(a, b)
    if a.start_col0 ~= b.start_col0 then
      return a.start_col0 < b.start_col0
    end
    return a.end_col0 > b.end_col0
  end)

  local merged = {}
  local last_end = -1
  for _, sp in ipairs(spans) do
    if sp.start_col0 >= last_end then
      table.insert(merged, sp)
      last_end = sp.end_col0
    end
  end
  return merged
end

--- Backward-compatible helper returning the trailing top-level type span on a line.
---@param line string
---@param min_len integer|nil
---@return integer|nil, integer|nil
function M.find_op_type_span(line, min_len)
  local spans = M.find_clutter_spans(line, { min_type_len = min_len or 12, min_attr_len = 99999 })
  if #spans == 0 then
    return nil, nil
  end
  local last = spans[#spans]
  return last.start_col0, last.end_col0
end

--- Apply clutter conceal extmarks only to `[start_lnum, end_lnum]` (1-based inclusive).
---@param bufnr integer
---@param start_lnum integer
---@param end_lnum integer
---@param cfg table
local function apply_clutter_range(bufnr, start_lnum, end_lnum, cfg)
  local total = vim.api.nvim_buf_line_count(bufnr)
  local s = math.max(1, start_lnum)
  local e = math.min(total, end_lnum)
  if s > e then
    return
  end
  vim.api.nvim_buf_clear_namespace(bufnr, NS_CLUTTER, s - 1, e)
  local lines = vim.api.nvim_buf_get_lines(bufnr, s - 1, e, false)
  for idx, line in ipairs(lines) do
    local row0 = (s - 1) + (idx - 1)
    local spans = M.find_clutter_spans(line, cfg)
    for _, sp in ipairs(spans) do
      pcall(vim.api.nvim_buf_set_extmark, bufnr, NS_CLUTTER, row0, sp.start_col0, {
        end_row = row0,
        end_col = sp.end_col0,
        conceal = sp.conceal,
      })
    end
  end
end

--- Apply or clear comprehensive clutter conceal (types + attrs + optional locs) on `bufnr`.
--- For buffers > 1500 lines, uses viewport-only incremental conceal so huge IR stays O(1) fast.
--- Uses `concealcursor = ""` so the line under the cursor automatically expands in full.
---@param bufnr integer
---@param winid integer
---@param enabled boolean
---@param opts table|integer|nil options table or legacy min_len integer
function M.apply_type_conceal(bufnr, winid, enabled, opts)
  M.clear_types(bufnr)
  if not vim.api.nvim_buf_is_valid(bufnr) or not vim.api.nvim_win_is_valid(winid) then
    return
  end

  local cfg = type(opts) == "table" and opts or { min_type_len = opts or 12, min_attr_len = 12 }

  if not enabled then
    local loc_marks = vim.api.nvim_buf_get_extmarks(bufnr, NS_LOC, 0, -1, { limit = 1 })
    if #loc_marks == 0 then
      vim.wo[winid].conceallevel = 0
    end
    return
  end

  vim.wo[winid].conceallevel = 2
  vim.wo[winid].concealcursor = ""

  local total = vim.api.nvim_buf_line_count(bufnr)
  if total <= VIEWPORT_THRESHOLD then
    apply_clutter_range(bufnr, 1, total, cfg)
    return
  end

  -- Large buffer: viewport-only incremental conceal refreshed on scroll
  viewport_state[bufnr] = cfg
  local function refresh_viewport(w)
    if not viewport_state[bufnr] or not vim.api.nvim_buf_is_valid(bufnr) or not vim.api.nvim_win_is_valid(w) then
      return
    end
    if vim.api.nvim_win_get_buf(w) ~= bufnr then
      return
    end
    local top = vim.fn.line("w0", w)
    local bot = vim.fn.line("w$", w)
    -- In headless mode `w0`/`w$` may both be 1; ensure at least a screenful is covered
    if bot <= top then
      bot = top + 60
    end
    apply_clutter_range(bufnr, top - VIEWPORT_PAD, bot + VIEWPORT_PAD, cfg)
  end

  refresh_viewport(winid)
  vim.api.nvim_create_autocmd({ "WinScrolled", "BufWinEnter" }, {
    group = VIEWPORT_AUGROUP,
    buffer = bufnr,
    callback = function()
      local w = vim.api.nvim_get_current_win()
      if vim.api.nvim_win_is_valid(w) and vim.api.nvim_win_get_buf(w) == bufnr then
        refresh_viewport(w)
      end
    end,
  })
end

--- Apply `loc(...)` conceal extmarks to a buffer showing Raw MLIR lines.
---@param bufnr integer
---@param winid integer
---@param enabled boolean
function M.apply_raw_conceal(bufnr, winid, enabled)
  M.clear(bufnr)
  if not vim.api.nvim_buf_is_valid(bufnr) or not vim.api.nvim_win_is_valid(winid) then
    return
  end

  if not enabled then
    local clutter_marks = vim.api.nvim_buf_get_extmarks(bufnr, NS_CLUTTER, 0, -1, { limit = 1 })
    if #clutter_marks == 0 then
      vim.wo[winid].conceallevel = 0
    end
    return
  end

  vim.wo[winid].conceallevel = 2
  vim.wo[winid].concealcursor = ""

  local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  for lnum, line in ipairs(lines) do
    if not line:match("^#loc[%w_$.-]*%s*=") then
      local matches = loc.find_locs_in_line(line)
      for _, m in ipairs(matches) do
        local start_col0 = m.start_col - 1
        local end_col0 = m.end_col
        if start_col0 > 0 and line:byte(start_col0) == 32 then
          start_col0 = start_col0 - 1
        end
        vim.api.nvim_buf_set_extmark(bufnr, NS_LOC, lnum - 1, start_col0, {
          end_row = lnum - 1,
          end_col = end_col0,
          conceal = "",
        })
      end
    end
  end
end

--- Fold contiguous blocks of `#loc... = ...` definition lines in `winid`.
---@param bufnr integer
---@param winid integer
function M.fold_definition_blocks(bufnr, winid)
  if not vim.api.nvim_buf_is_valid(bufnr) or not vim.api.nvim_win_is_valid(winid) then
    return
  end

  local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  local ranges = {}
  local start_lnum = nil

  local function is_def_line(line)
    return line:match("^#loc[%w_$.-]*%s*=") ~= nil
  end

  for lnum, line in ipairs(lines) do
    if is_def_line(line) then
      if not start_lnum then
        start_lnum = lnum
      end
    else
      if start_lnum then
        if lnum - 1 > start_lnum then
          table.insert(ranges, { start_lnum, lnum - 1 })
        end
        start_lnum = nil
      end
    end
  end
  if start_lnum and #lines > start_lnum then
    table.insert(ranges, { start_lnum, #lines })
  end

  if #ranges == 0 then
    return
  end

  vim.api.nvim_win_call(winid, function()
    if vim.wo[winid].diff then
      return
    end
    vim.wo[winid].foldmethod = "manual"
    vim.cmd("silent! normal! zE")
    for _, r in ipairs(ranges) do
      vim.cmd(string.format("silent! %d,%dfold", r[1], r[2]))
    end
  end)
end

return M
