-- MLIR Location parser, normalizer, and clean-view stripper.
-- Parses top/bottom `#locN = loc(...)` definitions, recursively flattens
-- `fused[...]` / `callsite(...)` / `"name"(...)`, and builds bidirectional
-- mappings between buffer line numbers and canonical source locations.

local M = {}

--- Check whether byte at `idx` in `s` is an identifier character.
---@param s string
---@param idx integer
---@return boolean
local function is_ident_char(s, idx)
  if idx < 1 or idx > #s then
    return false
  end
  local b = s:byte(idx)
  return (b >= 48 and b <= 57) -- 0-9
    or (b >= 65 and b <= 90) -- A-Z
    or (b >= 97 and b <= 122) -- a-z
    or b == 95 -- _
    or b == 36 -- $
end

--- Given `s` and the 1-based index of an opening `(` or `[`, find the matching
--- closing delimiter while skipping quoted string literals.
---@param s string
---@param open_idx integer
---@param open_ch string
---@param close_ch string
---@return integer|nil
local function find_matching_delim(s, open_idx, open_ch, close_ch)
  local open_b = open_ch:byte(1)
  local close_b = close_ch:byte(1)
  local depth = 0
  local in_str = false
  local i = open_idx
  local n = #s
  while i <= n do
    local b = s:byte(i)
    if in_str then
      if b == 92 then -- backslash escape
        i = i + 2
      elseif b == 34 then -- '"'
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

--- Scan a single line and return all `loc(...)` occurrences outside strings and comments.
--- Each item: { start_col = 1-based inclusive, end_col = 1-based inclusive, body = inner text }
---@param line string
---@return table[]
function M.find_locs_in_line(line)
  local results = {}
  local i = 1
  local n = #line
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
        -- `//` comment: stop scanning this line
        break
      elseif
        b == 108 -- 'l'
        and line:sub(i, i + 3) == "loc("
        and not is_ident_char(line, i - 1)
      then
        local close_idx = find_matching_delim(line, i + 3, "(", ")")
        if close_idx then
          local body = line:sub(i + 4, close_idx - 1)
          table.insert(results, {
            start_col = i,
            end_col = close_idx,
            body = body,
          })
          i = close_idx + 1
        else
          i = i + 4
        end
      else
        i = i + 1
      end
    end
  end

  return results
end

--- Compute brace delta (`{` minus `}`) outside strings and `//` comments.
---@param line string
---@return integer open_count, integer close_count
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
      elseif b == 123 then -- '{'
        opens = opens + 1
      elseif b == 125 then -- '}'
        closes = closes + 1
      end
      i = i + 1
    end
  end
  return opens, closes
end

--- Split a comma-separated list at depth 0 (ignoring nested (), [], <> and strings).
---@param s string
---@return string[]
local function split_top_level(s)
  local parts = {}
  local start = 1
  local depth_paren, depth_brack, depth_angle = 0, 0, 0
  local in_str = false
  local i, n = 1, #s
  while i <= n do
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
      elseif b == 40 then
        depth_paren = depth_paren + 1
      elseif b == 41 then
        depth_paren = math.max(0, depth_paren - 1)
      elseif b == 91 then
        depth_brack = depth_brack + 1
      elseif b == 93 then
        depth_brack = math.max(0, depth_brack - 1)
      elseif b == 60 then
        depth_angle = depth_angle + 1
      elseif b == 62 then
        depth_angle = math.max(0, depth_angle - 1)
      elseif b == 44 and depth_paren == 0 and depth_brack == 0 and depth_angle == 0 then
        table.insert(parts, vim.trim(s:sub(start, i - 1)))
        start = i + 1
      end
      i = i + 1
    end
  end
  local tail = vim.trim(s:sub(start))
  if tail ~= "" then
    table.insert(parts, tail)
  end
  return parts
end

--- Find top-level keyword ` at ` inside a `callsite(...)` body.
---@param s string
---@return integer|nil
local function find_top_level_at(s)
  local depth_paren, depth_brack, depth_angle = 0, 0, 0
  local in_str = false
  local i, n = 1, #s
  while i <= n do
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
      elseif b == 40 then
        depth_paren = depth_paren + 1
      elseif b == 41 then
        depth_paren = math.max(0, depth_paren - 1)
      elseif b == 91 then
        depth_brack = depth_brack + 1
      elseif b == 93 then
        depth_brack = math.max(0, depth_brack - 1)
      elseif b == 60 then
        depth_angle = depth_angle + 1
      elseif b == 62 then
        depth_angle = math.max(0, depth_angle - 1)
      elseif
        depth_paren == 0
        and depth_brack == 0
        and depth_angle == 0
        and s:sub(i, i + 3) == " at "
      then
        return i
      end
      i = i + 1
    end
  end
  return nil
end

--- Normalize a file:line:col string into a canonical key (and short display label).
---@param expr string
---@return string
local function normalize_leaf(expr)
  -- FileLineColLoc: "path/to/file.mlir":8:10 or "path":8:10 to 9:12
  local path, rest = expr:match('^"([^"]+)":(.+)$')
  if path and rest then
    return path .. ":" .. vim.trim(rest)
  end
  -- Plain quoted NameLoc: "my_name"
  local name = expr:match('^"([^"]+)"$')
  if name then
    return "name:" .. name
  end
  return expr
end

--- Recursively expand a loc expression (without outer `loc(...)` wrapper) into
--- a list of canonical leaf location keys. `unknown` locations are ignored.
---@param expr string
---@param alias_table table<string, string>
---@param out table<string, boolean>
---@param visited table<string, boolean>
local function expand_expr(expr, alias_table, out, visited)
  expr = vim.trim(expr)
  if expr == "" or expr == "unknown" then
    return
  end

  -- Unwrap nested `loc(...)` if present
  if expr:sub(1, 4) == "loc(" and expr:sub(-1) == ")" then
    local close_idx = find_matching_delim(expr, 4, "(", ")")
    if close_idx == #expr then
      expand_expr(expr:sub(5, -2), alias_table, out, visited)
      return
    end
  end

  -- Alias reference: #loc, #loc12, #loc_foo
  if expr:match("^#loc[%w_$.-]*$") then
    if visited[expr] then
      return
    end
    visited[expr] = true
    local target = alias_table[expr]
    if target then
      expand_expr(target, alias_table, out, visited)
    end
    visited[expr] = nil
    return
  end

  -- FusedLoc: fused[...] or fused<metadata>[...]
  if expr:sub(1, 5) == "fused" then
    local bracket_start = expr:find("%[", 6)
    if bracket_start then
      local bracket_end = find_matching_delim(expr, bracket_start, "[", "]")
      if bracket_end then
        local inner = expr:sub(bracket_start + 1, bracket_end - 1)
        for _, part in ipairs(split_top_level(inner)) do
          expand_expr(part, alias_table, out, visited)
        end
        return
      end
    end
  end

  -- CallSiteLoc: callsite(callee at caller)
  if expr:sub(1, 9) == "callsite(" and expr:sub(-1) == ")" then
    local inner = expr:sub(10, -2)
    local at_idx = find_top_level_at(inner)
    if at_idx then
      local callee = vim.trim(inner:sub(1, at_idx - 1))
      local caller = vim.trim(inner:sub(at_idx + 4))
      local before_count = 0
      for _ in pairs(out) do
        before_count = before_count + 1
      end
      expand_expr(callee, alias_table, out, visited)
      -- Also include caller so cross-pass matches work even if callee is unknown
      local after_count = 0
      for _ in pairs(out) do
        after_count = after_count + 1
      end
      if after_count == before_count then
        expand_expr(caller, alias_table, out, visited)
      end
      return
    end
  end

  -- NameLoc with child: "name"(child)
  if expr:sub(1, 1) == '"' then
    -- Find closing quote
    local i = 2
    local n = #expr
    while i <= n do
      local b = expr:byte(i)
      if b == 92 then
        i = i + 2
      elseif b == 34 then
        break
      else
        i = i + 1
      end
    end
    if i < n and expr:byte(i + 1) == 40 and expr:byte(n) == 41 then
      local child = expr:sub(i + 2, n - 1)
      local name_part = expr:sub(1, i)
      local before = 0
      for _ in pairs(out) do
        before = before + 1
      end
      expand_expr(child, alias_table, out, visited)
      local after = 0
      for _ in pairs(out) do
        after = after + 1
      end
      -- If child resolved to nothing (e.g. unknown), keep the name itself
      if after == before then
        out[normalize_leaf(name_part)] = true
      end
      return
    end
  end

  out[normalize_leaf(expr)] = true
end

--- Expand a raw `loc(...)` body into a sorted list of canonical location strings.
---@param body string
---@param alias_table table<string, string>
---@return string[]
function M.expand_loc_body(body, alias_table)
  local set = {}
  expand_expr(body, alias_table, set, {})
  local list = {}
  for k in pairs(set) do
    table.insert(list, k)
  end
  table.sort(list)
  return list
end

--- Shorten a canonical location for UI display (e.g. `to_llvm_pipeline.mlir:8:10`).
---@param loc_key string
---@return string
function M.short_label(loc_key)
  local path, rest = loc_key:match("^(.+/[^/]+):(%d+.*)$")
  if path and rest then
    local base = vim.fs.basename(path)
    return base .. ":" .. rest
  end
  return loc_key
end

--- Strip all `loc(...)` segments from a line cleanly (preserving syntax validity).
---@param line string
---@param matches table[]
---@return string
local function strip_locs_from_line(line, matches)
  if #matches == 0 then
    return line
  end
  local out = {}
  local cursor = 1
  for _, m in ipairs(matches) do
    local s = m.start_col
    -- Also consume one leading space when present so we don't leave trailing/double spaces.
    if s > cursor and line:byte(s - 1) == 32 then
      s = s - 1
    end
    if s > cursor then
      table.insert(out, line:sub(cursor, s - 1))
    end
    cursor = m.end_col + 1
  end
  if cursor <= #line then
    table.insert(out, line:sub(cursor))
  end
  return table.concat(out)
end

--- Check if a line is a top-level `#loc... = loc(...)` definition.
---@param line string
---@return string|nil alias_name, string|nil body
local function parse_loc_def_line(line)
  local alias, rest = line:match("^(#loc[%w_$.-]*)%s*=%s*(loc%(.*%))%s*$")
  if not alias then
    return nil, nil
  end
  local close_idx = find_matching_delim(rest, 4, "(", ")")
  if close_idx == #rest then
    return alias, rest:sub(5, -2)
  end
  return nil, nil
end

--- Build a complete analyzed snapshot from raw pass lines.
---
--- Returns an index structure supporting both Clean mode (stripped loc) and Raw mode:
---   alias_table: table<string, string>
---   raw_lines: string[]
---   clean_lines: string[]
---   raw_to_clean: table<integer, integer>
---   clean_to_raw: table<integer, integer>
---   loc_def_lines: table<integer, boolean>  (1-based raw line numbers)
---   raw_line_locs: table<integer, string[]> (1-based raw line -> canonical locs)
---   clean_line_locs: table<integer, string[]> (1-based clean line -> canonical locs)
---   raw_loc_to_lines: table<string, integer[]>
---   clean_loc_to_lines: table<string, integer[]>
---   has_locs: boolean
---@param raw_lines string[]
---@return table
function M.analyze(raw_lines)
  local alias_table = {}
  local loc_def_lines = {}
  local line_matches = {}

  -- Pass 1: collect `#loc... = loc(...)` definitions (both top and bottom of snapshot)
  for lnum, line in ipairs(raw_lines) do
    local alias, body = parse_loc_def_line(line)
    if alias and body then
      alias_table[alias] = body
      loc_def_lines[lnum] = true
    end
  end

  -- Pass 2: build clean lines, extract per-line loc occurrences, and pair `{}` blocks
  local clean_lines = {}
  local raw_to_clean = {}
  local clean_to_raw = {}
  local raw_line_loc_sets = {}
  local brace_stack = {} -- stack of raw line numbers that opened a block
  local has_locs = next(alias_table) ~= nil

  local function add_locs(lnum, locs)
    if #locs == 0 then
      return
    end
    local set = raw_line_loc_sets[lnum]
    if not set then
      set = {}
      raw_line_loc_sets[lnum] = set
    end
    for _, k in ipairs(locs) do
      set[k] = true
    end
  end

  for lnum, line in ipairs(raw_lines) do
    if not loc_def_lines[lnum] then
      local matches = M.find_locs_in_line(line)
      line_matches[lnum] = matches
      if #matches > 0 then
        has_locs = true
      end

      -- Expand locs found on this line.
      -- Heuristic: if a line has multiple locs (e.g., func header with arg locs + trailing op loc),
      -- the LAST loc at end-of-line is the Op's own loc; otherwise collect all locs on the line.
      local trailing_locs = nil
      local all_locs = {}
      for idx, m in ipairs(matches) do
        local expanded = M.expand_loc_body(m.body, alias_table)
        for _, k in ipairs(expanded) do
          table.insert(all_locs, k)
        end
        if idx == #matches then
          local after = vim.trim(line:sub(m.end_col + 1))
          if after == "" or after:sub(1, 2) == "//" then
            trailing_locs = expanded
          end
        end
      end

      local effective_locs = (trailing_locs and #trailing_locs > 0) and trailing_locs or all_locs
      add_locs(lnum, effective_locs)

      -- Track `{}` nesting so region ops like `affine.for ... { ... } loc(#loc4)`
      -- propagate their closing-brace loc back to the opening header line.
      local opens, closes = count_braces(line)
      local closed_headers = {}
      for _ = 1, closes do
        local opener = table.remove(brace_stack)
        if opener then
          table.insert(closed_headers, opener)
        end
      end
      if #closed_headers > 0 and trailing_locs and #trailing_locs > 0 then
        for _, opener in ipairs(closed_headers) do
          -- Prefer the op's own closing-brace loc on its opening header line
          if not raw_line_loc_sets[opener] then
            add_locs(opener, trailing_locs)
          end
        end
      end
      for _ = 1, opens do
        table.insert(brace_stack, lnum)
      end

      -- Produce clean line (skip blank lines only if they were pure loc defs, already skipped)
      local cleaned = strip_locs_from_line(line, matches)
      table.insert(clean_lines, cleaned)
      local clnum = #clean_lines
      raw_to_clean[lnum] = clnum
      clean_to_raw[clnum] = lnum
    end
  end

  -- Pass 3: finalize sorted lists and inverted indexes
  local raw_line_locs = {}
  local clean_line_locs = {}
  local raw_loc_to_lines = {}
  local clean_loc_to_lines = {}

  for lnum, set in pairs(raw_line_loc_sets) do
    local list = {}
    for k in pairs(set) do
      table.insert(list, k)
    end
    table.sort(list)
    if #list > 0 then
      raw_line_locs[lnum] = list
      for _, k in ipairs(list) do
        raw_loc_to_lines[k] = raw_loc_to_lines[k] or {}
        table.insert(raw_loc_to_lines[k], lnum)
      end
      local clnum = raw_to_clean[lnum]
      if clnum then
        clean_line_locs[clnum] = list
        for _, k in ipairs(list) do
          clean_loc_to_lines[k] = clean_loc_to_lines[k] or {}
          table.insert(clean_loc_to_lines[k], clnum)
        end
      end
    end
  end

  for _, lines in pairs(raw_loc_to_lines) do
    table.sort(lines)
  end
  for _, lines in pairs(clean_loc_to_lines) do
    table.sort(lines)
  end

  return {
    alias_table = alias_table,
    raw_lines = raw_lines,
    clean_lines = clean_lines,
    raw_to_clean = raw_to_clean,
    clean_to_raw = clean_to_raw,
    loc_def_lines = loc_def_lines,
    raw_line_locs = raw_line_locs,
    clean_line_locs = clean_line_locs,
    raw_loc_to_lines = raw_loc_to_lines,
    clean_loc_to_lines = clean_loc_to_lines,
    has_locs = has_locs,
  }
end

--- Given an analyzed snapshot and a mode (`"clean"` or `"raw"`), return the
--- canonical locs for a 1-based line number.
---@param analysis table
---@param mode "clean"|"raw"
---@param lnum integer
---@return string[]
function M.get_line_locs(analysis, mode, lnum)
  if mode == "clean" then
    return analysis.clean_line_locs[lnum] or {}
  end
  return analysis.raw_line_locs[lnum] or {}
end

--- Find all 1-based line numbers in `target_analysis` matching any loc in `locs`.
---@param target_analysis table
---@param mode "clean"|"raw"
---@param locs string[]
---@return integer[]
function M.find_matching_lines(target_analysis, mode, locs)
  if not locs or #locs == 0 then
    return {}
  end
  local lookup = mode == "clean" and target_analysis.clean_loc_to_lines
    or target_analysis.raw_loc_to_lines
  local seen = {}
  local result = {}
  for _, k in ipairs(locs) do
    local lines = lookup[k]
    if lines then
      for _, ln in ipairs(lines) do
        if not seen[ln] then
          seen[ln] = true
          table.insert(result, ln)
        end
      end
    end
  end
  table.sort(result)
  return result
end

return M
