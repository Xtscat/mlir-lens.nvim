-- MLIR IR reading & navigation helpers (works without LSP, including custom dialects):
--   1. Scope-aware SSA / Symbol underline highlighting (distinguishing Def vs Use)
--   2. Def / Use navigation (gD, ]u, [u)
--   3. Forward / Backward dataflow slicing (dims unrelated ops in current function)

local M = {}

local NS_WORD = vim.api.nvim_create_namespace("mlir_lens_ssa_word")
local NS_SLICE = vim.api.nvim_create_namespace("mlir_lens_slice")

-- Active slice state per buffer: bufnr -> { kind, root_token, lines_set }
local active_slices = {}

-- Per-buffer cache keyed by changedtick so CursorMoved never re-copies/re-scans whole files:
-- bufnr -> { tick = integer, lines = string[], scopes = table[] }
local buf_cache = {}
local debounce_timers = {}

local LARGE_BUF_LINES = 1500
local MAX_SCOPE_SCAN_LINES = 20000
local DEBOUNCE_MS = 40

--- Clean up cached tables and pending debounce timer for `bufnr`.
---@param bufnr integer
function M.drop_cache(bufnr)
  buf_cache[bufnr] = nil
  active_slices[bufnr] = nil
  local t = debounce_timers[bufnr]
  if t then
    pcall(t.stop, t)
    pcall(t.close, t)
    debounce_timers[bufnr] = nil
  end
end

--- Setup highlight groups for SSA def/use underlines and dataflow slice dimming.
function M.setup_highlights()
  local is_light = vim.o.background == "light"
  local defs = {
    MlirLensSsaUse = { default = true, underline = true },
    MlirLensSsaDef = is_light and { default = true, underline = true, bold = true, bg = "#e8f4f8" }
      or { default = true, underline = true, bold = true, bg = "#263b4d" },
    MlirLensSliceDim = is_light and { default = true, fg = "#a0a8b0" }
      or { default = true, fg = "#565f89" },
    MlirLensSliceFocus = is_light and { default = true, bg = "#eef6ff" }
      or { default = true, bg = "#1f2f40" },
  }
  for group, opts in pairs(defs) do
    vim.api.nvim_set_hl(0, group, opts)
  end
end

--- Check if byte is valid inside an MLIR identifier body (after %, #, @, ^, !).
---@param b integer|nil
---@return boolean
local function is_mlir_id_byte(b)
  if not b then
    return false
  end
  return (b >= 48 and b <= 57) -- 0-9
    or (b >= 65 and b <= 90) -- A-Z
    or (b >= 97 and b <= 122) -- a-z
    or b == 95 -- _
    or b == 36 -- $
    or b == 46 -- .
    or b == 45 -- - (allowed in attribute/dialect names, trimmed if trailing)
end

--- Check if byte is valid inside an SSA value name (after `%`).
--- Stops before `#` (result index like `%0#1`) or `:` (tuple count `%0:2`).
---@param b integer|nil
---@return boolean
local function is_ssa_id_byte(b)
  if not b then
    return false
  end
  return (b >= 48 and b <= 57)
    or (b >= 65 and b <= 90)
    or (b >= 97 and b <= 122)
    or b == 95
    or b == 36
    or b == 46
end

--- Extract the MLIR token under 0-based column `col0` in `line`.
--- Returns `{ kind = "ssa"|"attr"|"type"|"sym"|"block", token = "%12", base = "%12" }` or nil.
---@param line string
---@param col0 integer
---@return table|nil
function M.token_at_cursor(line, col0)
  local n = #line
  if n == 0 then
    return nil
  end
  local pos = math.min(math.max(col0 + 1, 1), n)

  -- Walk left to find a sigil: %, #, @, ^, !
  local s = pos
  while s > 1 do
    local b = line:byte(s)
    if b == 37 or b == 35 or b == 64 or b == 94 or b == 33 then
      break
    end
    if not is_mlir_id_byte(b) then
      -- Check if cursor is right on the sigil? No, not an id char
      return nil
    end
    s = s - 1
  end

  local sigil = line:byte(s)
  local kind
  if sigil == 37 then
    kind = "ssa"
  elseif sigil == 35 then
    kind = "attr"
  elseif sigil == 64 then
    kind = "sym"
  elseif sigil == 94 then
    kind = "block"
  elseif sigil == 33 then
    kind = "type"
  else
    return nil
  end

  -- Make sure the sigil is not inside a string literal or comment
  local in_str = false
  local i = 1
  while i < s do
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
      elseif b == 47 and i < n and line:byte(i + 1) == 47 then
        return nil
      end
      i = i + 1
    end
  end
  if in_str then
    return nil
  end

  local checker = kind == "ssa" and is_ssa_id_byte or is_mlir_id_byte
  local e = s + 1
  while e <= n and checker(line:byte(e)) do
    e = e + 1
  end
  e = e - 1
  if e < s + 1 then
    return nil
  end
  -- Trim trailing '-' or '.'
  while e > s and (line:byte(e) == 45 or line:byte(e) == 46) do
    e = e - 1
  end
  if pos < s or pos > e then
    return nil
  end

  local token = line:sub(s, e)
  return {
    kind = kind,
    token = token,
    start_col = s,
    end_col = e,
  }
end

--- Compute `{` and `}` counts outside strings and `//` comments.
---@param line string
---@return integer opens, integer closes
local function count_braces(line)
  local opens, closes = 0, 0
  local i, n = 1, #line
  local in_str = false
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
      elseif b == 47 and i < n and line:byte(i + 1) == 47 then
        break
      elseif b == 123 then
        opens = opens + 1
      elseif b == 125 then
        closes = closes + 1
      end
      i = i + 1
    end
  end
  return opens, closes
end

--- Check if a line starts a new isolated SSA scope (function or kernel region).
---@param line string
---@return boolean
local function is_scope_opener(line)
  if
    line:match("^%s*func%.func%s")
    or line:match("^%s*llvm%.func%s")
    or line:match("^%s*gpu%.func%s")
    or line:match("^%s*spirv%.func%s")
    or line:match("^%s*tt%.func%s")
    or line:match('device_kernel')
  then
    local opens, closes = count_braces(line)
    return opens > closes
  end
  return false
end

--- Build the sorted list of isolated SSA scope ranges `{ start_lnum, end_lnum }` once per tick.
---@param lines string[]
---@return table[]
local function compute_all_scopes(lines)
  local stack = {}
  local depth = 0
  local scopes = {}

  for lnum, line in ipairs(lines) do
    local opens, closes = count_braces(line)
    local trimmed = line:match("^%s*(.*)")
    if trimmed and trimmed:sub(1, 1) == "}" then
      for _ = 1, closes do
        depth = math.max(0, depth - 1)
        local top = stack[#stack]
        if top and top.depth == depth then
          table.remove(stack)
          if top.is_scope then
            table.insert(scopes, { start_lnum = top.lnum, end_lnum = lnum })
          end
        end
      end
      if opens > 0 then
        local scope_flag = is_scope_opener(line)
        for k = 1, opens do
          table.insert(stack, { lnum = lnum, depth = depth, is_scope = scope_flag and k == 1 })
          depth = depth + 1
        end
      end
    else
      if opens > 0 then
        local scope_flag = is_scope_opener(line)
        for k = 1, opens do
          table.insert(stack, { lnum = lnum, depth = depth, is_scope = scope_flag and k == 1 })
          depth = depth + 1
        end
      end
      for _ = 1, closes do
        depth = math.max(0, depth - 1)
        local top = stack[#stack]
        if top and top.depth == depth then
          table.remove(stack)
          if top.is_scope then
            table.insert(scopes, { start_lnum = top.lnum, end_lnum = lnum })
          end
        end
      end
    end
  end

  return scopes
end

--- Return cached `{ lines, scopes }` for `bufnr`, refreshing only when changedtick changes.
---@param bufnr integer
---@return table
local function get_cached_buf(bufnr)
  local tick = vim.api.nvim_buf_get_changedtick(bufnr)
  local entry = buf_cache[bufnr]
  if entry and entry.tick == tick then
    return entry
  end
  local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  local scopes = compute_all_scopes(lines)
  entry = { tick = tick, lines = lines, scopes = scopes }
  buf_cache[bufnr] = entry
  return entry
end

--- Pick the tightest enclosing SSA scope `{ start_lnum, end_lnum }` from precomputed `scopes`.
---@param scopes table[]
---@param total_lines integer
---@param target_lnum integer
---@return integer, integer
local function pick_scope_from_list(scopes, total_lines, target_lnum)
  local best_s, best_e = 1, total_lines
  local best_span = total_lines + 1
  for _, sc in ipairs(scopes) do
    if sc.start_lnum <= target_lnum and target_lnum <= sc.end_lnum then
      local span = sc.end_lnum - sc.start_lnum
      if span < best_span then
        best_span = span
        best_s, best_e = sc.start_lnum, sc.end_lnum
      end
    end
  end
  return best_s, best_e
end

--- Find the tightest enclosing SSA scope `{ start_lnum, end_lnum }` (1-based) containing `target_lnum`.
--- Falls back to the full buffer when not inside a function/kernel body.
---@param lines string[]
---@param target_lnum integer
---@return integer scope_start, integer scope_end
function M.find_scope_range(lines, target_lnum)
  local scopes = compute_all_scopes(lines)
  return pick_scope_from_list(scopes, #lines, target_lnum)
end

--- Scan `line` for all exact occurrences of `token` (outside strings and comments),
--- classifying each as `is_def = true/false`.
---@param line string
---@param token string
---@param kind string
---@return table[] occurrences { start_col = 1-based, end_col = 1-based, is_def = boolean }
local function find_occurrences_in_line(line, token, kind)
  local results = {}
  local tlen = #token
  local n = #line
  local in_str = false
  local i = 1
  local checker = kind == "ssa" and is_ssa_id_byte or is_mlir_id_byte

  -- Pre-check where `=` sits for LHS SSA definitions (`%0 = ...`, `%0, %1 = ...`, `%0:2 = ...`)
  local eq_pos = nil
  if kind == "ssa" then
    local lhs = line:match("^(%s*%%[^=]+)=")
    if lhs then
      -- Exclude `affine.for %arg = ...` (handled separately below)
      if not line:match("^%s*[%a_][%w_%.]*%s") then
        eq_pos = #lhs + 1
      end
    end
  end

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
        break
      elseif line:sub(i, i + tlen - 1) == token then
        local prev_ok = (i == 1) or not checker(line:byte(i - 1))
        local next_b = line:byte(i + tlen)
        local next_ok = (not next_b) or not checker(next_b)
        if prev_ok and next_ok then
          local is_def = false
          if kind == "ssa" then
            if eq_pos and i < eq_pos then
              is_def = true
            elseif line:match("^%s*%^bb[%w_]*%s*%(") or line:match("^%s*[%a_]+%.func%s") then
              -- Block argument or function argument definition (`%arg0: type`)
              local after = line:sub(i + tlen)
              if after:match("^%s*:") or after:match("^%s*loc%(") then
                is_def = true
              end
            elseif
              line:match("^%s*affine%.for%s+" .. vim.pesc(token) .. "[^%w_$%.]")
              or line:match("^%s*scf%.for%s+" .. vim.pesc(token) .. "[^%w_$%.]")
              or line:match("iter_args%(.*" .. vim.pesc(token) .. "%s*=")
            then
              is_def = true
            end
          elseif kind == "attr" or kind == "type" then
            if line:match("^%s*" .. vim.pesc(token) .. "%s*=") then
              is_def = true
            end
          elseif kind == "sym" then
            if line:match("func%s+private%s+" .. vim.pesc(token)) or line:match("func%s+" .. vim.pesc(token)) or line:match("module%s+" .. vim.pesc(token)) then
              is_def = true
            end
          elseif kind == "block" then
            if line:match("^%s*" .. vim.pesc(token) .. "%s*[:%(]") then
              is_def = true
            end
          end

          table.insert(results, {
            start_col = i,
            end_col = i + tlen - 1,
            is_def = is_def,
          })
          i = i + tlen
        else
          i = i + 1
        end
      else
        i = i + 1
      end
    end
  end

  return results
end

--- Collect all occurrences of `tok` within its valid MLIR scope in `lines`.
---@param lines string[]
---@param lnum integer 1-based cursor line
---@param tok table result of `token_at_cursor`
---@param precomputed_scopes table[]|nil optional cached scopes
---@param range_limit table|nil optional `{ min_line, max_line }` window clamp for huge scopes
---@return table[] list of `{ lnum, start_col, end_col, is_def }`
function M.find_all_occurrences(lines, lnum, tok, precomputed_scopes, range_limit)
  local scope_start, scope_end
  if tok.kind == "ssa" or tok.kind == "block" then
    if precomputed_scopes then
      scope_start, scope_end = pick_scope_from_list(precomputed_scopes, #lines, lnum)
    else
      scope_start, scope_end = M.find_scope_range(lines, lnum)
    end
  else
    scope_start, scope_end = 1, #lines
  end

  if range_limit and (scope_end - scope_start + 1) > MAX_SCOPE_SCAN_LINES then
    scope_start = math.max(scope_start, range_limit.min_line)
    scope_end = math.min(scope_end, range_limit.max_line)
  end

  local all = {}
  for ln = scope_start, scope_end do
    local occs = find_occurrences_in_line(lines[ln], tok.token, tok.kind)
    for _, o in ipairs(occs) do
      table.insert(all, {
        lnum = ln,
        start_col = o.start_col,
        end_col = o.end_col,
        is_def = o.is_def,
      })
    end
  end
  return all
end

--- Clear SSA/symbol cursor underline highlights in `bufnr`.
---@param bufnr integer
function M.clear_word_highlights(bufnr)
  if bufnr and vim.api.nvim_buf_is_valid(bufnr) then
    vim.api.nvim_buf_clear_namespace(bufnr, NS_WORD, 0, -1)
  end
end

--- Perform the actual highlight update using the changedtick cache.
---@param bufnr integer
---@param winid integer
local function do_update_word_highlights(bufnr, winid)
  M.clear_word_highlights(bufnr)
  if not vim.api.nvim_buf_is_valid(bufnr) or not vim.api.nvim_win_is_valid(winid) then
    return
  end
  local cursor = vim.api.nvim_win_get_cursor(winid)
  local lnum, col0 = cursor[1], cursor[2]
  local line = vim.api.nvim_buf_get_lines(bufnr, lnum - 1, lnum, false)[1] or ""
  local tok = M.token_at_cursor(line, col0)
  if not tok then
    return
  end

  local cached = get_cached_buf(bufnr)
  local top_line = math.max(1, vim.fn.line("w0", winid) - 200)
  local bot_line = math.min(#cached.lines, vim.fn.line("w$", winid) + 200)
  local occs = M.find_all_occurrences(cached.lines, lnum, tok, cached.scopes, {
    min_line = top_line,
    max_line = bot_line,
  })
  if #occs == 0 then
    return
  end

  for _, o in ipairs(occs) do
    local hl = o.is_def and "MlirLensSsaDef" or "MlirLensSsaUse"
    pcall(vim.api.nvim_buf_set_extmark, bufnr, NS_WORD, o.lnum - 1, o.start_col - 1, {
      end_row = o.lnum - 1,
      end_col = o.end_col,
      hl_group = hl,
      priority = 250,
    })
  end
end

--- Update cursor SSA/symbol underline highlights in `bufnr` / `winid`.
--- Uses changedtick caching and automatic 40ms debouncing on large buffers (> 1500 lines).
---@param bufnr integer
---@param winid integer
function M.update_word_highlights(bufnr, winid)
  if not vim.api.nvim_buf_is_valid(bufnr) or not vim.api.nvim_win_is_valid(winid) then
    return
  end
  local line_count = vim.api.nvim_buf_line_count(bufnr)
  if line_count <= LARGE_BUF_LINES then
    do_update_word_highlights(bufnr, winid)
    return
  end

  local timer = debounce_timers[bufnr]
  if not timer then
    timer = vim.uv.new_timer()
    debounce_timers[bufnr] = timer
  end
  timer:stop()
  timer:start(
    DEBOUNCE_MS,
    0,
    vim.schedule_wrap(function()
      if vim.api.nvim_buf_is_valid(bufnr) and vim.api.nvim_win_is_valid(winid) then
        do_update_word_highlights(bufnr, winid)
      end
    end)
  )
end

--- Jump to the definition of the MLIR token under the cursor (`gD`).
---@param bufnr integer
---@param winid integer
function M.goto_def(bufnr, winid)
  local cursor = vim.api.nvim_win_get_cursor(winid)
  local lnum, col0 = cursor[1], cursor[2]
  local line = vim.api.nvim_buf_get_lines(bufnr, lnum - 1, lnum, false)[1] or ""
  local tok = M.token_at_cursor(line, col0)
  if not tok then
    vim.notify("mlir-lens: Place cursor on an SSA value, #attr, !type, @sym, or ^bb", vim.log.levels.INFO)
    return
  end
  local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  local occs = M.find_all_occurrences(lines, lnum, tok)
  for _, o in ipairs(occs) do
    if o.is_def then
      vim.cmd("normal! m'")
      vim.api.nvim_win_set_cursor(winid, { o.lnum, o.start_col - 1 })
      vim.cmd("normal! zz")
      return
    end
  end
  vim.notify("mlir-lens: Definition not found in scope for " .. tok.token, vim.log.levels.INFO)
end

--- Jump to next/previous occurrence of the MLIR token under cursor (`]u` / `[u`).
---@param bufnr integer
---@param winid integer
---@param delta integer +1 or -1
function M.jump_use(bufnr, winid, delta)
  local cursor = vim.api.nvim_win_get_cursor(winid)
  local lnum, col0 = cursor[1], cursor[2]
  local line = vim.api.nvim_buf_get_lines(bufnr, lnum - 1, lnum, false)[1] or ""
  local tok = M.token_at_cursor(line, col0)
  if not tok then
    return
  end
  local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  local occs = M.find_all_occurrences(lines, lnum, tok)
  if #occs <= 1 then
    return
  end

  local cur_idx = 1
  for i, o in ipairs(occs) do
    if o.lnum == lnum and col0 + 1 >= o.start_col and col0 + 1 <= o.end_col then
      cur_idx = i
      break
    end
  end
  local next_idx = ((cur_idx - 1 + delta) % #occs) + 1
  local target = occs[next_idx]
  vim.api.nvim_win_set_cursor(winid, { target.lnum, target.start_col - 1 })
  vim.cmd("normal! zz")
  vim.notify(
    string.format("mlir-lens: %s (%d/%d%s)", tok.token, next_idx, #occs, target.is_def and ", def" or ""),
    vim.log.levels.INFO
  )
end

--- Extract all SSA names defined on `line` and all SSA names used on `line`.
---@param line string
---@return string[] defs, string[] uses
local function extract_line_ssa_io(line)
  local defs, uses = {}, {}
  local def_set, use_set = {}, {}

  -- Scan all %ssa tokens outside strings and comments
  local tokens = {}
  local i, n = 1, #line
  local in_str = false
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
        break
      elseif b == 37 then
        local e = i + 1
        while e <= n and is_ssa_id_byte(line:byte(e)) do
          e = e + 1
        end
        if e > i + 1 then
          table.insert(tokens, { name = line:sub(i, e - 1), pos = i })
          i = e
        else
          i = i + 1
        end
      else
        i = i + 1
      end
    end
  end

  if #tokens == 0 then
    return defs, uses
  end

  -- Determine def positions on this line
  local lhs = line:match("^(%s*%%[^=]+)=")
  local eq_pos = (lhs and not line:match("^%s*[%a_][%w_%.]*%s")) and (#lhs + 1) or nil
  local is_header_args = line:match("^%s*%^bb[%w_]*%s*%(") ~= nil
    or line:match("^%s*[%a_]+%.func%s") ~= nil
  local is_loop = line:match("^%s*affine%.for%s") ~= nil or line:match("^%s*scf%.for%s") ~= nil

  for idx, t in ipairs(tokens) do
    local is_def = false
    if eq_pos and t.pos < eq_pos then
      is_def = true
    elseif is_header_args then
      is_def = true
    elseif is_loop and idx == 1 then
      is_def = true
    end

    if is_def then
      if not def_set[t.name] then
        def_set[t.name] = true
        table.insert(defs, t.name)
      end
    else
      if not use_set[t.name] then
        use_set[t.name] = true
        table.insert(uses, t.name)
      end
    end
  end

  return defs, uses
end

--- Compute a backward or forward SSA dataflow slice inside the enclosing function scope.
---@param lines string[]
---@param lnum integer 1-based line
---@param direction "backward"|"forward"
---@param seed_ssa string|nil optional specific SSA token under cursor
---@return table { scope_start, scope_end, keep_lines = table<integer, boolean>, count = integer }
function M.compute_slice(lines, lnum, direction, seed_ssa)
  local scope_start, scope_end = M.find_scope_range(lines, lnum)

  -- Build def -> line and use -> lines maps within scope
  local def_line = {}
  local use_lines = {}
  local line_defs = {}
  local line_uses = {}

  for ln = scope_start, scope_end do
    local defs, uses = extract_line_ssa_io(lines[ln])
    line_defs[ln] = defs
    line_uses[ln] = uses
    for _, d in ipairs(defs) do
      def_line[d] = ln
    end
    for _, u in ipairs(uses) do
      use_lines[u] = use_lines[u] or {}
      table.insert(use_lines[u], ln)
    end
  end

  local keep = { [lnum] = true }
  local queue = {}
  local seen_ssa = {}

  local function enqueue_ssa(name)
    if name and not seen_ssa[name] then
      seen_ssa[name] = true
      table.insert(queue, name)
    end
  end

  if direction == "backward" then
    if seed_ssa then
      enqueue_ssa(seed_ssa)
    end
    for _, u in ipairs(line_uses[lnum] or {}) do
      enqueue_ssa(u)
    end
    -- Also include side-effecting mutators (store/copy/fill) that write into a memref we read
    local head = 1
    while head <= #queue do
      local ssa = queue[head]
      head = head + 1
      local dln = def_line[ssa]
      if dln and not keep[dln] then
        keep[dln] = true
        for _, u in ipairs(line_uses[dln] or {}) do
          enqueue_ssa(u)
        end
      end
    end
  else
    if seed_ssa then
      enqueue_ssa(seed_ssa)
    else
      for _, d in ipairs(line_defs[lnum] or {}) do
        enqueue_ssa(d)
      end
      -- If side-effect op has no LHS def (e.g. store/call void), seed with its operand SSAs
      if #queue == 0 then
        for _, u in ipairs(line_uses[lnum] or {}) do
          enqueue_ssa(u)
        end
      end
    end
    local head = 1
    while head <= #queue do
      local ssa = queue[head]
      head = head + 1
      for _, uln in ipairs(use_lines[ssa] or {}) do
        if not keep[uln] then
          keep[uln] = true
          for _, d in ipairs(line_defs[uln] or {}) do
            enqueue_ssa(d)
          end
        end
      end
    end
  end

  local count = 0
  for _ in pairs(keep) do
    count = count + 1
  end

  return {
    scope_start = scope_start,
    scope_end = scope_end,
    keep_lines = keep,
    count = count,
  }
end

--- Check whether `bufnr` currently has an active dataflow slice.
---@param bufnr integer
---@return boolean
function M.has_active_slice(bufnr)
  return active_slices[bufnr] ~= nil
end

--- Clear active dataflow slice dimming in `bufnr`.
---@param bufnr integer
function M.clear_slice(bufnr)
  active_slices[bufnr] = nil
  if bufnr and vim.api.nvim_buf_is_valid(bufnr) then
    vim.api.nvim_buf_clear_namespace(bufnr, NS_SLICE, 0, -1)
  end
end

--- Toggle backward or forward dataflow slice in `bufnr` / `winid`.
---@param bufnr integer
---@param winid integer
---@param direction "backward"|"forward"
function M.toggle_slice(bufnr, winid, direction)
  local cursor = vim.api.nvim_win_get_cursor(winid)
  local lnum, col0 = cursor[1], cursor[2]
  local prev = active_slices[bufnr]
  if prev and prev.direction == direction and prev.lnum == lnum then
    M.clear_slice(bufnr)
    vim.notify("mlir-lens: Cleared dataflow slice", vim.log.levels.INFO)
    return
  end

  M.clear_slice(bufnr)
  local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  local line = lines[lnum] or ""
  local tok = M.token_at_cursor(line, col0)
  local seed = (tok and tok.kind == "ssa") and tok.token or nil

  local slice = M.compute_slice(lines, lnum, direction, seed)
  active_slices[bufnr] = {
    direction = direction,
    lnum = lnum,
    slice = slice,
  }

  local total = slice.scope_end - slice.scope_start + 1
  for ln = slice.scope_start, slice.scope_end do
    -- Always keep scope opening/closing braces readable
    if not slice.keep_lines[ln] and ln ~= slice.scope_start and ln ~= slice.scope_end then
      local text = lines[ln] or ""
      if #text > 0 then
        pcall(vim.api.nvim_buf_set_extmark, bufnr, NS_SLICE, ln - 1, 0, {
          end_row = ln - 1,
          end_col = #text,
          hl_group = "MlirLensSliceDim",
          priority = 300,
        })
      end
    end
  end

  vim.notify(
    string.format(
      "mlir-lens: %s slice (%d/%d lines) — press %s or <Esc> to clear",
      direction,
      slice.count,
      total,
      direction == "forward" and "<leader>ms" or "<leader>mS"
    ),
    vim.log.levels.INFO
  )
end

return M
