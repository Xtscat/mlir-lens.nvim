-- SSA-renumbering-tolerant diff engine for MLIR passes.
-- Computes alignments on normalized IR (ignoring mechanical SSA/block renumbering)
-- while keeping the real, valid MLIR text untouched in Neovim buffers so LSP works
-- cleanly and only genuine structural/op changes are highlighted.

local M = {}

local NS_DIFF = vim.api.nvim_create_namespace("mlir_lens_ssa_diff")

--- Normalize a single MLIR line so pure SSA renumbering (%7 -> %3, %alloc_6 -> %alloc_8)
--- and block label renumbering (^bb0 -> ^bb1) do not create false diff noise.
--- Preserves string literals, %argN, and constant base names (%c0_i64, %c1_i64).
---@param line string
---@return string
function M.normalize_line(line)
  local out = {}
  local i, n = 1, #line
  local in_str = false

  while i <= n do
    local b = line:byte(i)
    if in_str then
      if b == 92 and i < n then
        out[#out + 1] = line:sub(i, i + 1)
        i = i + 2
      elseif b == 34 then
        in_str = false
        out[#out + 1] = '"'
        i = i + 1
      else
        out[#out + 1] = line:sub(i, i)
        i = i + 1
      end
    else
      if b == 34 then
        in_str = true
        out[#out + 1] = '"'
        i = i + 1
      elseif b == 47 and i < n and line:byte(i + 1) == 47 then
        -- Preserve comments verbatim
        out[#out + 1] = line:sub(i)
        break
      elseif b == 37 then -- '%' SSA value
        local s, e, name = line:find("^%%([%w_$%.#]+)", i)
        if s then
          if name:match("^arg%d+$") then
            out[#out + 1] = "%" .. name
          else
            local const_base = name:match("^(c%-?%d+_[%w]+)_%d+$")
            if const_base then
              out[#out + 1] = "%" .. const_base
            elseif name:match("^c%-?%d+_[%w]+$") then
              out[#out + 1] = "%" .. name
            else
              out[#out + 1] = "%_"
            end
          end
          i = e + 1
        else
          out[#out + 1] = "%"
          i = i + 1
        end
      elseif b == 94 then -- '^' block label
        local s, e = line:find("^%^bb%d+", i)
        if s then
          out[#out + 1] = "^bb_"
          i = e + 1
        else
          out[#out + 1] = "^"
          i = i + 1
        end
      else
        out[#out + 1] = line:sub(i, i)
        i = i + 1
      end
    end
  end

  return table.concat(out)
end

--- Compute SSA-normalized diff hunks between two clean IR line arrays.
--- Each hunk is `{ start_a, count_a, start_b, count_b }` (1-based indices from `vim.diff`).
---@param left_lines string[]
---@param right_lines string[]
---@return table { hunks = table[], changed = boolean, added = integer, removed = integer }
function M.compute_hunks(left_lines, right_lines)
  local norm_a = {}
  local norm_b = {}
  for i, l in ipairs(left_lines) do
    norm_a[i] = M.normalize_line(l)
  end
  for i, l in ipairs(right_lines) do
    norm_b[i] = M.normalize_line(l)
  end

  local str_a = table.concat(norm_a, "\n") .. "\n"
  local str_b = table.concat(norm_b, "\n") .. "\n"
  if str_a == str_b then
    return { hunks = {}, changed = false, added = 0, removed = 0 }
  end

  local hunks = vim.diff(str_a, str_b, {
    result_type = "indices",
    algorithm = "patience",
  })
  if type(hunks) ~= "table" then
    hunks = {}
  end

  local added, removed = 0, 0
  for _, h in ipairs(hunks) do
    removed = removed + (h[2] or 0)
    added = added + (h[4] or 0)
  end

  return {
    hunks = hunks,
    changed = (#hunks > 0),
    added = added,
    removed = removed,
  }
end

--- Clear SSA-diff extmarks from a buffer.
---@param bufnr integer|nil
function M.clear(bufnr)
  if bufnr and vim.api.nvim_buf_is_valid(bufnr) then
    vim.api.nvim_buf_clear_namespace(bufnr, NS_DIFF, 0, -1)
  end
end

--- Create `count` subtle filler virtual lines to keep left/right panes vertically aligned.
---@param count integer
---@return table[]
local function make_filler_lines(count)
  local filler = {}
  local bar = string.rep("·", 72)
  for _ = 1, count do
    table.insert(filler, { { bar, "MlirLensDiffFiller" } })
  end
  return filler
end

--- Place `count` alignment filler virtual lines on `bufnr` anchored at 1-based `anchor_line`.
--- When `anchor_line == 0` (insertion/deletion before line 1), place them above line 1.
---@param bufnr integer
---@param anchor_line integer
---@param count integer
local function add_filler(bufnr, anchor_line, count)
  if count <= 0 then
    return
  end
  local line_count = vim.api.nvim_buf_line_count(bufnr)
  if line_count == 0 then
    return
  end
  local above = (anchor_line <= 0)
  local row0 = above and 0 or math.min(anchor_line - 1, line_count - 1)
  pcall(vim.api.nvim_buf_set_extmark, bufnr, NS_DIFF, row0, 0, {
    virt_lines = make_filler_lines(count),
    virt_lines_above = above,
    priority = 100,
  })
end

--- Render SSA-normalized diff highlights and alignment filler lines onto Left and Right buffers.
---@param left_buf integer
---@param right_buf integer
---@param hunks table[]
function M.render(left_buf, right_buf, hunks)
  M.clear(left_buf)
  M.clear(right_buf)
  if
    not left_buf
    or not right_buf
    or not vim.api.nvim_buf_is_valid(left_buf)
    or not vim.api.nvim_buf_is_valid(right_buf)
  then
    return
  end

  local left_total = vim.api.nvim_buf_line_count(left_buf)
  local right_total = vim.api.nvim_buf_line_count(right_buf)

  local function mark_line(buf, lnum, hl, sign, sign_hl)
    if lnum < 1 then
      return
    end
    local max_l = buf == left_buf and left_total or right_total
    if lnum > max_l then
      return
    end
    pcall(vim.api.nvim_buf_set_extmark, buf, NS_DIFF, lnum - 1, 0, {
      line_hl_group = hl,
      sign_text = sign,
      sign_hl_group = sign_hl,
      priority = 120,
    })
  end

  for _, h in ipairs(hunks) do
    local sa, ca, sb, cb = h[1], h[2], h[3], h[4]

    if ca > 0 and cb == 0 then
      -- Pure deletion from Left
      for i = 0, ca - 1 do
        mark_line(left_buf, sa + i, "DiffDelete", "-", "DiagnosticError")
      end
      add_filler(right_buf, sb, ca)
    elseif ca == 0 and cb > 0 then
      -- Pure addition in Right
      for i = 0, cb - 1 do
        mark_line(right_buf, sb + i, "DiffAdd", "+", "DiagnosticOk")
      end
      add_filler(left_buf, sa, cb)
    else
      -- Replacement / modification block
      local common = math.min(ca, cb)
      for i = 0, common - 1 do
        mark_line(left_buf, sa + i, "DiffChange", "~", "DiagnosticWarn")
        mark_line(right_buf, sb + i, "DiffChange", "~", "DiagnosticWarn")
      end
      if ca > cb then
        for i = common, ca - 1 do
          mark_line(left_buf, sa + i, "DiffDelete", "-", "DiagnosticError")
        end
        add_filler(right_buf, sb + cb - 1, ca - cb)
      elseif cb > ca then
        for i = common, cb - 1 do
          mark_line(right_buf, sb + i, "DiffAdd", "+", "DiagnosticOk")
        end
        add_filler(left_buf, sa + ca - 1, cb - ca)
      end
    end
  end
end

--- Find the next/previous hunk start line on `side` (`"left"` or `"right"`).
---@param hunks table[]
---@param side "left"|"right"
---@param cur_lnum integer
---@param delta integer +1 for next, -1 for previous
---@return integer|nil target_line, integer|nil hunk_idx
function M.find_adjacent_hunk(hunks, side, cur_lnum, delta)
  if not hunks or #hunks == 0 then
    return nil, nil
  end
  local function hunk_line(h)
    local start_ln = side == "left" and h[1] or h[3]
    return math.max(1, start_ln)
  end

  if delta > 0 then
    for i, h in ipairs(hunks) do
      local ln = hunk_line(h)
      if ln > cur_lnum then
        return ln, i
      end
    end
    return hunk_line(hunks[1]), 1
  else
    for i = #hunks, 1, -1 do
      local ln = hunk_line(hunks[i])
      if ln < cur_lnum then
        return ln, i
      end
    end
    return hunk_line(hunks[#hunks]), #hunks
  end
end

--- Map a 1-based line number on `side` (`"left"` or `"right"`) to its corresponding
--- line(s) on the opposite side using SSA-normalized diff hunks — works with zero debuginfo!
---
--- Returns:
---   {
---     kind = "same" | "hunk" | "deleted" | "added",
---     hunk_idx = integer|nil,
---     src_lines = integer[],
---     dst_lines = integer[],
---   }
---@param hunks table[]
---@param side "left"|"right"
---@param lnum integer
---@param left_len integer
---@param right_len integer
---@return table
function M.map_line_across(hunks, side, lnum, left_len, right_len)
  local offset = 0 -- right_lnum - left_lnum in unchanged regions
  for idx, h in ipairs(hunks or {}) do
    local sa, ca, sb, cb = h[1], h[2], h[3], h[4]
    if side == "left" then
      local hunk_start = ca > 0 and sa or (sa + 1)
      local hunk_end = sa + ca - 1
      if ca > 0 and lnum >= sa and lnum <= hunk_end then
        local src, dst = {}, {}
        for i = sa, hunk_end do
          src[#src + 1] = i
        end
        for i = sb, sb + cb - 1 do
          if i >= 1 and i <= right_len then
            dst[#dst + 1] = i
          end
        end
        return {
          kind = cb == 0 and "deleted" or "hunk",
          hunk_idx = idx,
          src_lines = src,
          dst_lines = dst,
        }
      elseif lnum < hunk_start then
        local mapped = math.max(1, math.min(right_len, lnum + offset))
        return {
          kind = "same",
          src_lines = { lnum },
          dst_lines = { mapped },
        }
      end
      offset = offset + (cb - ca)
    else
      local hunk_start = cb > 0 and sb or (sb + 1)
      local hunk_end = sb + cb - 1
      if cb > 0 and lnum >= sb and lnum <= hunk_end then
        local src, dst = {}, {}
        for i = sb, hunk_end do
          src[#src + 1] = i
        end
        for i = sa, sa + ca - 1 do
          if i >= 1 and i <= left_len then
            dst[#dst + 1] = i
          end
        end
        return {
          kind = ca == 0 and "added" or "hunk",
          hunk_idx = idx,
          src_lines = src,
          dst_lines = dst,
        }
      elseif lnum < hunk_start then
        local mapped = math.max(1, math.min(left_len, lnum - offset))
        return {
          kind = "same",
          src_lines = { lnum },
          dst_lines = { mapped },
        }
      end
      offset = offset + (cb - ca)
    end
  end

  -- Past the last hunk
  local mapped
  if side == "left" then
    mapped = math.max(1, math.min(right_len, lnum + offset))
  else
    mapped = math.max(1, math.min(left_len, lnum - offset))
  end
  return {
    kind = "same",
    src_lines = { lnum },
    dst_lines = { mapped },
  }
end

return M
