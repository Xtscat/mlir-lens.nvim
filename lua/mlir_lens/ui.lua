-- Interactive 3-pane MLIR Pass Viewer & Op Evolution Tracker UI:
--   [ Pass Sidebar ] | [ Left (Before / A) ] | [ Right (After / B) ]

local conceal = require("mlir_lens.conceal")
local diff = require("mlir_lens.diff")
local ir_nav = require("mlir_lens.ir_nav")
local loc = require("mlir_lens.loc")
local parser = require("mlir_lens.parser")
local stream = require("mlir_lens.stream")

local M = {}

local NS_MATCH = vim.api.nvim_create_namespace("mlir_lens_loc_match")
local NS_HINT = vim.api.nvim_create_namespace("mlir_lens_loc_hint")
local NS_SIDEBAR = vim.api.nvim_create_namespace("mlir_lens_sidebar")

local AUGROUP = vim.api.nvim_create_augroup("MlirLensViewer", { clear = true })

---@type table|nil
local active_session = nil

--- Define default highlight groups adapting to light and dark colorschemes.
function M.setup_highlights()
  local is_light = vim.o.background == "light"
  local defs = {
    -- Keep foreground untouched so syntax highlighting stays legible in both themes
    MlirLensLocMatch = is_light and { default = true, bg = "#fff3cd" }
      or { default = true, bg = "#2d4f67" },
    MlirLensDiffFiller = { default = true, link = "NonText" },
    MlirLensSidebarA = { default = true, link = "DiagnosticOk" },
    MlirLensSidebarB = { default = true, link = "DiagnosticInfo" },
    MlirLensSidebarChanged = { default = true, link = "DiffAdd" },
    MlirLensSidebarUnchanged = { default = true, link = "Comment" },
    MlirLensSidebarHeader = { default = true, link = "Title" },
    MlirLensSignMatch = { default = true, link = "DiagnosticInfo" },
    MlirLensSignPeer = { default = true, link = "Comment" },
  }
  for group, opts in pairs(defs) do
    vim.api.nvim_set_hl(0, group, opts)
  end
  ir_nav.setup_highlights()
end

--- Sanitize a pass name for use in temporary cache filenames.
---@param s string
---@return string
local function safe_filename(s)
  return (s:gsub("[^%w%-_]", "_"):sub(1, 48))
end

--- Pick a cache directory for materialized clean/raw pass `.mlir` buffers.
--- Prefer a hidden folder next to the source dump so project-local LSP `root_dir`
--- checks (like `.nvim.lua`'s `requires_dir(root)`) automatically attach!
---@param source_path string
---@param configured_dir string|nil
---@return string
local function resolve_cache_dir(source_path, configured_dir)
  local pid_suffix = "s_" .. tostring(vim.fn.getpid())
  if configured_dir and configured_dir ~= "" then
    local dir = vim.fs.normalize(configured_dir) .. "/" .. pid_suffix
    vim.fn.mkdir(dir, "p")
    return dir
  end
  local base_dir = vim.fn.isdirectory(source_path) == 1 and source_path
    or vim.fs.dirname(source_path)
  local local_root = base_dir .. "/.mlir_lens_cache"
  local local_cache = local_root .. "/" .. pid_suffix
  local ok = pcall(vim.fn.mkdir, local_cache, "p")
  if ok and vim.fn.isdirectory(local_cache) == 1 and vim.fn.filewritable(local_cache) == 2 then
    return vim.fs.normalize(local_cache)
  end
  local fallback = vim.fn.stdpath("cache") .. "/mlir_lens/" .. pid_suffix
  vim.fn.mkdir(fallback, "p")
  return vim.fs.normalize(fallback)
end

--- Remove temporary cache files created by this session.
---@param session table
local function cleanup_cache(session)
  if not session or not session.cache_files then
    return
  end
  for _, f in ipairs(session.cache_files) do
    pcall(vim.uv.fs_unlink, f)
  end
  session.cache_files = {}
  -- Remove session cache dir (and parent `.mlir_lens_cache` if now empty)
  if session.cache_dir then
    pcall(vim.uv.fs_rmdir, session.cache_dir)
    pcall(vim.uv.fs_rmdir, vim.fs.dirname(session.cache_dir))
  end
end

--- Return the currently visible list of passes (respecting `hide_unchanged`).
---@param session table
---@return MlirLensEntry[]
local function visible_passes(session)
  local out = {}
  for _, p in ipairs(session.data.passes) do
    local is_unchanged = p.stats_computed and (not p.changed)
    if not session.hide_unchanged or (not is_unchanged) or p.index == session.left_idx or p.index == session.right_idx then
      table.insert(out, p)
    end
  end
  return out
end

--- Find the index of the previous pass relative to `idx` (skipping unchanged if enabled).
---@param session table
---@param idx integer
---@return integer
local function prev_pass_idx(session, idx)
  if idx <= 1 then
    return 1
  end
  if session.hide_unchanged then
    for i = idx - 1, 1, -1 do
      local p = session.data.passes[i]
      if (not p.stats_computed) or p.changed then
        return i
      end
    end
  end
  return idx - 1
end

--- Clear loc match highlights and virtual text in both IR buffers.
---@param session table
local function clear_loc_highlights(session)
  for _, key in ipairs({ "left_buf", "right_buf" }) do
    local b = session[key]
    if b and vim.api.nvim_buf_is_valid(b) then
      vim.api.nvim_buf_clear_namespace(b, NS_MATCH, 0, -1)
      vim.api.nvim_buf_clear_namespace(b, NS_HINT, 0, -1)
    end
  end
  session.last_match = nil
end

--- Format a compact label for a list of canonical locs.
---@param locs string[]
---@return string
local function format_loc_summary(locs)
  local labels = {}
  for i = 1, math.min(2, #locs) do
    table.insert(labels, loc.short_label(locs[i]))
  end
  local text = table.concat(labels, ", ")
  if #locs > 2 then
    text = text .. string.format(" (+%d)", #locs - 2)
  end
  return text
end

--- Format the winbar for Left or Right IR pane, optionally appending current loc status.
---@param session table
---@param side "left"|"right"
---@param status_suffix string|nil
local function update_pane_winbar(session, side, status_suffix)
  local winid = side == "left" and session.left_win or session.right_win
  local idx = side == "left" and session.left_idx or session.right_idx
  local entry = session.data.passes[idx]
  if not winid or not entry or not vim.api.nvim_win_is_valid(winid) then
    return
  end
  local tag = side == "left" and "BEFORE" or "AFTER"
  local elide_tag = ""
  if (entry.elided_count or 0) > 0 then
    elide_tag = string.format(
      " %%#DiagnosticWarn#[elided %d: %s]%%*",
      entry.elided_count,
      stream.format_bytes(entry.elided_bytes or 0)
    )
  end
  local suffix = status_suffix and ("  │  " .. status_suffix) or ""
  vim.wo[winid].winbar = string.format(
    " %%#Title#%s%%* [%d] %s %%#Comment#(%s)%%*%s%s",
    tag,
    entry.index,
    entry.name,
    session.view_mode,
    elide_tag,
    suffix
  )
end

--- Update cross-pane loc highlights whenever the cursor moves in Left or Right pane.
---@param session table
---@param side "left"|"right"
local function update_loc_tracking(session, side)
  if not session or session.closing then
    return
  end
  local src_win = side == "left" and session.left_win or session.right_win
  local dst_win = side == "left" and session.right_win or session.left_win
  local src_buf = side == "left" and session.left_buf or session.right_buf
  local dst_buf = side == "left" and session.right_buf or session.left_buf
  local src_pass = session.data.passes[side == "left" and session.left_idx or session.right_idx]
  local dst_pass = session.data.passes[side == "left" and session.right_idx or session.left_idx]

  if
    not src_win
    or not dst_win
    or not vim.api.nvim_win_is_valid(src_win)
    or not vim.api.nvim_win_is_valid(dst_win)
    or not src_buf
    or not dst_buf
    or not vim.api.nvim_buf_is_valid(src_buf)
    or not vim.api.nvim_buf_is_valid(dst_buf)
    or not src_pass
    or not dst_pass
  then
    return
  end

  clear_loc_highlights(session)

  local src_analysis = parser.ensure_analysis(src_pass, session.data)
  local dst_analysis = parser.ensure_analysis(dst_pass, session.data)
  local lnum = vim.api.nvim_win_get_cursor(src_win)[1]
  local line_locs = loc.get_line_locs(src_analysis, session.view_mode, lnum)
  local other_side = side == "left" and "right" or "left"

  local dst_label = side == "left" and "after" or "before"
  local use_loc = #line_locs > 0
  local dst_lines = {}
  local src_lines = { lnum }
  local label_text = ""
  local status = ""

  if use_loc then
    dst_lines = loc.find_matching_lines(dst_analysis, session.view_mode, line_locs)
    src_lines = loc.find_matching_lines(src_analysis, session.view_mode, line_locs)
    local coarse = #dst_lines > (session.max_loc_signs or 20)
    local loc_summary = format_loc_summary(line_locs)

    -- If loc is coarse and we have SSA-diff hunks, fall back to precise hunk mapping for navigation
    -- while still letting user press `prefix .. "o"` to highlight the full loc family.
    if coarse and session.ssa_hunks and not session.loc_line_hl then
      local left_len = vim.api.nvim_buf_line_count(session.left_buf)
      local right_len = vim.api.nvim_buf_line_count(session.right_buf)
      local mapped = diff.map_line_across(session.ssa_hunks, side, lnum, left_len, right_len)
      src_lines = mapped.src_lines
      dst_lines = mapped.dst_lines
      label_text = string.format("diff-map (loc %s)", loc_summary)
      if mapped.kind == "same" then
        status = string.format("%%#Comment#same op → L%d in %s%%*", dst_lines[1] or 0, dst_label)
      elseif #dst_lines > 0 then
        status = string.format(
          "%%#DiagnosticInfo#hunk #%d → %d line(s) in %s%%*",
          mapped.hunk_idx or 0,
          #dst_lines,
          dst_label
        )
      else
        local tag = side == "left" and "Erased" or "New"
        status = string.format("%%#DiagnosticWarn#hunk #%d → %s%%*", mapped.hunk_idx or 0, tag)
      end
    else
      label_text = loc_summary
      local use_line_hl = session.loc_line_hl or (session.diff_mode == "off" and not coarse)
      if (not coarse) or session.loc_line_hl then
        for _, dst_ln in ipairs(dst_lines) do
          local mark_opts = {
            sign_text = "▸",
            sign_hl_group = "MlirLensSignMatch",
            priority = 200,
          }
          if use_line_hl then
            mark_opts.line_hl_group = "MlirLensLocMatch"
          end
          pcall(vim.api.nvim_buf_set_extmark, dst_buf, NS_MATCH, dst_ln - 1, 0, mark_opts)
        end
      end
      if #dst_lines > 0 then
        status = string.format("%%#DiagnosticInfo#loc: %s → %d in %s%%*", loc_summary, #dst_lines, dst_label)
      else
        local tag = side == "left" and "Erased/Folded" or "New"
        status = string.format("%%#DiagnosticWarn#loc: %s → %s%%*", loc_summary, tag)
      end
    end
  else
    -- Debuginfo-free mode: use SSA-normalized diff alignment to map across passes!
    local left_len = vim.api.nvim_buf_line_count(session.left_buf)
    local right_len = vim.api.nvim_buf_line_count(session.right_buf)
    local hunks = session.ssa_hunks
    if not hunks then
      local l_lines = vim.api.nvim_buf_get_lines(session.left_buf, 0, -1, false)
      local r_lines = vim.api.nvim_buf_get_lines(session.right_buf, 0, -1, false)
      hunks = diff.compute_hunks(l_lines, r_lines).hunks
    end
    local mapped = diff.map_line_across(hunks, side, lnum, left_len, right_len)
    src_lines = mapped.src_lines
    dst_lines = mapped.dst_lines
    label_text = mapped.kind == "same" and "matched op"
      or string.format("diff hunk #%d", mapped.hunk_idx or 0)

    if session.loc_line_hl or mapped.kind == "hunk" then
      for _, dst_ln in ipairs(dst_lines) do
        local mark_opts = {
          sign_text = "▸",
          sign_hl_group = "MlirLensSignMatch",
          priority = 200,
        }
        if session.loc_line_hl then
          mark_opts.line_hl_group = "MlirLensLocMatch"
        end
        pcall(vim.api.nvim_buf_set_extmark, dst_buf, NS_MATCH, dst_ln - 1, 0, mark_opts)
      end
    end

    if mapped.kind == "same" then
      status = string.format("%%#Comment#→ L%d in %s%%*", dst_lines[1] or 0, dst_label)
    elseif #dst_lines > 0 then
      status = string.format(
        "%%#DiagnosticInfo#hunk #%d → %d line(s) in %s%%*",
        mapped.hunk_idx or 0,
        #dst_lines,
        dst_label
      )
    else
      local tag = side == "left" and "Erased" or "New"
      status = string.format("%%#DiagnosticWarn#hunk #%d → %s%%*", mapped.hunk_idx or 0, tag)
    end
  end

  update_pane_winbar(session, side, status)
  update_pane_winbar(session, other_side, nil)

  session.last_match = {
    source_side = side,
    source_lnum = lnum,
    locs = line_locs,
    label = label_text,
    src_lines = src_lines,
    dst_lines = dst_lines,
    dst_cycle_idx = 0,
  }
end

--- Jump directly to the opposite pane's matched Op (`gl`).
---@param session table
---@param side "left"|"right"
local function jump_to_match(session, side)
  if not session.last_match or session.last_match.source_side ~= side then
    update_loc_tracking(session, side)
  end
  local m = session.last_match
  if not m or #m.dst_lines == 0 then
    vim.notify("mlir-lens: No matching loc in opposite pass", vim.log.levels.INFO)
    return
  end
  local dst_win = side == "left" and session.right_win or session.left_win
  if vim.api.nvim_win_is_valid(dst_win) then
    vim.api.nvim_set_current_win(dst_win)
    vim.api.nvim_win_set_cursor(dst_win, { m.dst_lines[1], 0 })
    vim.cmd("normal! zz")
  end
end

--- Cycle through matched lines in the opposite pane without leaving current pane (`]l` / `[l`).
---@param session table
---@param side "left"|"right"
---@param delta integer +1 or -1
local function cycle_opposite_match(session, side, delta)
  if not session.last_match or session.last_match.source_side ~= side then
    update_loc_tracking(session, side)
  end
  local m = session.last_match
  if not m or #m.dst_lines == 0 then
    vim.notify("mlir-lens: No matching loc in opposite pass", vim.log.levels.INFO)
    return
  end
  local count = #m.dst_lines
  if m.dst_cycle_idx == 0 then
    m.dst_cycle_idx = delta > 0 and 1 or count
  else
    m.dst_cycle_idx = ((m.dst_cycle_idx - 1 + delta) % count) + 1
  end
  local target_ln = m.dst_lines[m.dst_cycle_idx]
  local dst_win = side == "left" and session.right_win or session.left_win
  if vim.api.nvim_win_is_valid(dst_win) then
    vim.api.nvim_win_call(dst_win, function()
      vim.api.nvim_win_set_cursor(dst_win, { target_ln, 0 })
      vim.cmd("normal! zz")
    end)
    vim.notify(
      string.format("mlir-lens: match %d/%d (line %d)", m.dst_cycle_idx, count, target_ln),
      vim.log.levels.INFO
    )
  end
end

--- Collect matched lines with `...` separators between non-contiguous line runs.
---@param buf_lines string[]
---@param line_nums integer[]
---@return string[]
local function extract_slice_lines(buf_lines, line_nums)
  if #line_nums == 0 then
    return { "  // (none — erased / folded / newly created)" }
  end
  local out = {}
  local prev = nil
  for _, ln in ipairs(line_nums) do
    if prev and ln > prev + 1 then
      table.insert(out, "  // ...")
    end
    local text = buf_lines[ln] or ""
    table.insert(out, string.format("%4d | %s", ln, text))
    prev = ln
  end
  return out
end

--- Open a focused floating window showing ONLY the before/after ops for the current loc or diff hunk (`gp`).
---@param session table
---@param side "left"|"right"
local function peek_op_evolution(session, side)
  if not session.last_match or session.last_match.source_side ~= side then
    update_loc_tracking(session, side)
  end
  local m = session.last_match
  if not m then
    vim.notify("mlir-lens: Nothing to peek on current line", vim.log.levels.INFO)
    return
  end

  local left_pass = session.data.passes[session.left_idx]
  local right_pass = session.data.passes[session.right_idx]
  local left_buf_lines = vim.api.nvim_buf_get_lines(session.left_buf, 0, -1, false)
  local right_buf_lines = vim.api.nvim_buf_get_lines(session.right_buf, 0, -1, false)

  local left_matched = side == "left" and m.src_lines or m.dst_lines
  local right_matched = side == "left" and m.dst_lines or m.src_lines

  local lines = {}
  table.insert(lines, string.format("// Focus: %s", m.label or "current op"))
  table.insert(lines, "")
  table.insert(
    lines,
    string.format(
      "// ===== BEFORE: [%d] %s (%d lines) =====",
      left_pass.index,
      left_pass.name,
      #left_matched
    )
  )
  for _, l in ipairs(extract_slice_lines(left_buf_lines, left_matched)) do
    table.insert(lines, l)
  end
  table.insert(lines, "")
  table.insert(
    lines,
    string.format(
      "// ===== AFTER:  [%d] %s (%d lines) =====",
      right_pass.index,
      right_pass.name,
      #right_matched
    )
  )
  for _, l in ipairs(extract_slice_lines(right_buf_lines, right_matched)) do
    table.insert(lines, l)
  end

  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].filetype = "mlir"

  local width = math.min(math.floor(vim.o.columns * 0.85), 140)
  local height = math.min(math.max(#lines + 2, 10), math.floor(vim.o.lines * 0.75))
  local row = math.floor((vim.o.lines - height) / 2)
  local col = math.floor((vim.o.columns - width) / 2)

  local win = vim.api.nvim_open_win(buf, true, {
    relative = "editor",
    width = width,
    height = height,
    row = row,
    col = col,
    style = "minimal",
    border = "rounded",
    title = " Op Evolution (q / <Esc> to close) ",
    title_pos = "center",
  })
  vim.wo[win].wrap = false
  vim.wo[win].cursorline = true

  local function close_peek()
    if vim.api.nvim_win_is_valid(win) then
      vim.api.nvim_win_close(win, true)
    end
  end
  vim.keymap.set("n", "q", close_peek, { buffer = buf, silent = true })
  vim.keymap.set("n", "<Esc>", close_peek, { buffer = buf, silent = true })
end

--- Render the Sidebar pass list buffer.
---@param session table
local function render_sidebar(session)
  if not session.sidebar_buf or not vim.api.nvim_buf_is_valid(session.sidebar_buf) then
    return
  end

  local list = visible_passes(session)
  session.sidebar_entries = list

  local lines = {}
  local highlights = {}

  local mode_tag = session.view_mode == "clean" and "clean" or "raw"
  local diff_tag = "diff:" .. (session.diff_mode or "ssa")
  local type_tag = session.hide_types and "types:…" or "types:full"
  local filt_tag = session.hide_unchanged and "changed-only" or "all"
  table.insert(lines, string.format(" MLIR Passes (%d/%d)", #list, #session.data.passes))
  table.insert(lines, string.format(" [%s|%s|%s|%s]", mode_tag, diff_tag, type_tag, filt_tag))
  table.insert(lines, string.rep("─", math.max(20, session.sidebar_width - 1)))

  table.insert(highlights, { 0, "MlirLensSidebarHeader" })
  table.insert(highlights, { 1, "Comment" })
  table.insert(highlights, { 2, "Comment" })

  session.sidebar_header_lines = #lines

  local cursor_target = nil
  for row_idx, p in ipairs(list) do
    local is_a = (p.index == session.left_idx)
    local is_b = (p.index == session.right_idx)
    local marker
    if is_a and is_b then
      marker = "[AB]"
    elseif is_a then
      marker = session.pinned_left and "[A*]" or "[A] "
    elseif is_b then
      marker = "[B] "
    else
      marker = "    "
    end

    local stat
    if not p.stats_computed then
      stat = stream.format_bytes(p.byte_size or 0)
    elseif not p.changed then
      stat = "(nc)"
    else
      stat = string.format("+%d -%d", p.added or 0, p.removed or 0)
    end

    local text = string.format("%s%2d %s  %s", marker, p.index, p.name, stat)
    table.insert(lines, text)

    local lnum0 = session.sidebar_header_lines + row_idx - 1
    if is_b then
      table.insert(highlights, { lnum0, "MlirLensSidebarB" })
      cursor_target = lnum0 + 1
    elseif is_a then
      table.insert(highlights, { lnum0, "MlirLensSidebarA" })
    elseif p.stats_computed and not p.changed then
      table.insert(highlights, { lnum0, "MlirLensSidebarUnchanged" })
    end
  end

  vim.bo[session.sidebar_buf].modifiable = true
  vim.api.nvim_buf_set_lines(session.sidebar_buf, 0, -1, false, lines)
  vim.bo[session.sidebar_buf].modifiable = false

  vim.api.nvim_buf_clear_namespace(session.sidebar_buf, NS_SIDEBAR, 0, -1)
  for _, h in ipairs(highlights) do
    pcall(vim.api.nvim_buf_set_extmark, session.sidebar_buf, NS_SIDEBAR, h[1], 0, {
      line_hl_group = h[2],
    })
  end

  if cursor_target and session.sidebar_win and vim.api.nvim_win_is_valid(session.sidebar_win) then
    local total = #lines
    vim.api.nvim_win_set_cursor(session.sidebar_win, { math.min(cursor_target, total), 0 })
  end
end

--- Apply current diff mode (`"ssa"`, `"raw"`, or `"off"`) on Left and Right windows.
---@param session table
local function sync_diff_mode(session)
  if
    not session.left_win
    or not session.right_win
    or not vim.api.nvim_win_is_valid(session.left_win)
    or not vim.api.nvim_win_is_valid(session.right_win)
  then
    return
  end

  local cur_win = vim.api.nvim_get_current_win()
  vim.api.nvim_win_call(session.left_win, function()
    vim.cmd("silent! diffoff")
    vim.wo[session.left_win].scrollbind = false
    vim.wo[session.left_win].cursorbind = false
  end)
  vim.api.nvim_win_call(session.right_win, function()
    vim.cmd("silent! diffoff")
    vim.wo[session.right_win].scrollbind = false
    vim.wo[session.right_win].cursorbind = false
  end)
  diff.clear(session.left_buf)
  diff.clear(session.right_buf)
  session.ssa_hunks = {}

  if session.diff_mode == "ssa" then
    local left_count = vim.api.nvim_buf_line_count(session.left_buf)
    local right_count = vim.api.nvim_buf_line_count(session.right_buf)
    local max_diff_lines = session.max_diff_lines or 50000
    if left_count > max_diff_lines or right_count > max_diff_lines then
      vim.notify(
        string.format(
          "mlir-lens: Pass exceeds %d lines (%d vs %d); skipping auto ssa-diff to keep UI fast",
          max_diff_lines,
          left_count,
          right_count
        ),
        vim.log.levels.WARN
      )
    else
      local left_lines = vim.api.nvim_buf_get_lines(session.left_buf, 0, -1, false)
      local right_lines = vim.api.nvim_buf_get_lines(session.right_buf, 0, -1, false)
      local res = diff.compute_hunks(left_lines, right_lines)
      session.ssa_hunks = res.hunks
      diff.render(session.left_buf, session.right_buf, res.hunks)

      -- Backfill exact stats into sidebar for adjacent passes in lazy mode
      if session.right_idx == session.left_idx + 1 then
        local rp = session.data.passes[session.right_idx]
        if rp and not rp.stats_computed then
          rp.changed = res.changed
          rp.added = res.added
          rp.removed = res.removed
          rp.stats_computed = true
        end
      end

      -- Keep both panes scrolling together cleanly like vimdiff
      vim.wo[session.left_win].scrollbind = true
      vim.wo[session.right_win].scrollbind = true
      vim.wo[session.left_win].cursorbind = true
      vim.wo[session.right_win].cursorbind = true
      vim.cmd("silent! syncbind")
    end

    if session.view_mode == "raw" then
      conceal.fold_definition_blocks(session.left_buf, session.left_win)
      conceal.fold_definition_blocks(session.right_buf, session.right_win)
    end
  elseif session.diff_mode == "raw" then
    vim.api.nvim_win_call(session.left_win, function()
      vim.cmd("silent! diffthis")
    end)
    vim.api.nvim_win_call(session.right_win, function()
      vim.cmd("silent! diffthis")
    end)
    vim.cmd("silent! diffupdate")
  else
    if session.view_mode == "raw" then
      conceal.fold_definition_blocks(session.left_buf, session.left_win)
      conceal.fold_definition_blocks(session.right_buf, session.right_win)
    end
  end

  if vim.api.nvim_win_is_valid(cur_win) then
    vim.api.nvim_set_current_win(cur_win)
  end
end

--- Cycle diff mode: ssa -> raw -> off -> ssa.
---@param session table
local function cycle_diff_mode(session)
  local order = { ssa = "raw", raw = "off", off = "ssa" }
  session.diff_mode = order[session.diff_mode] or "ssa"
  sync_diff_mode(session)
  render_sidebar(session)
end

--- Jump to next/previous SSA-diff hunk (`]c` / `[c`).
---@param session table
---@param side "left"|"right"
---@param delta integer
local function jump_diff_hunk(session, side, delta)
  if session.diff_mode == "raw" then
    vim.cmd("normal! " .. (delta > 0 and "]c" or "[c"))
    return
  end
  if session.diff_mode ~= "ssa" or not session.ssa_hunks or #session.ssa_hunks == 0 then
    vim.notify("mlir-lens: No structural diff hunks", vim.log.levels.INFO)
    return
  end
  local winid = side == "left" and session.left_win or session.right_win
  if not vim.api.nvim_win_is_valid(winid) then
    return
  end
  local cur_lnum = vim.api.nvim_win_get_cursor(winid)[1]
  local target, idx = diff.find_adjacent_hunk(session.ssa_hunks, side, cur_lnum, delta)
  if target then
    vim.api.nvim_win_set_cursor(winid, { target, 0 })
    vim.cmd("normal! zz")
    vim.notify(
      string.format("mlir-lens: hunk %d/%d", idx, #session.ssa_hunks),
      vim.log.levels.INFO
    )
  end
end

--- Helper to bind a single optional keymap from a user keymap table (`false` / `nil` skips).
---@param buf integer
---@param lhs string|false|nil
---@param rhs function
---@param desc string
local function bind_opt(buf, lhs, rhs, desc)
  if type(lhs) == "string" and lhs ~= "" then
    vim.keymap.set("n", lhs, rhs, { buffer = buf, silent = true, desc = desc })
  end
end

--- Determine which IR side (`"left"` or `"right"`) the current window belongs to.
---@param session table
---@return "left"|"right"
local function current_side(session)
  local win = vim.api.nvim_get_current_win()
  if win == session.right_win then
    return "right"
  end
  return "left"
end

--- Toggle clean conceal of types, attributes, and raw locs on both viewer panes.
---@param session table|nil
function M.toggle_clean(session)
  session = session or active_session
  if not session or session.closing then
    return
  end
  session.hide_types = not session.hide_types
  local clutter_opts = {
    min_type_len = session.type_min_len,
    min_attr_len = session.attr_min_len,
    hide_locs = session.view_mode == "raw" and session.hide_types,
  }
  conceal.apply_type_conceal(session.left_buf, session.left_win, session.hide_types, clutter_opts)
  conceal.apply_type_conceal(session.right_buf, session.right_win, session.hide_types, clutter_opts)
  render_sidebar(session)
end

--- Cycle diff mode (`ssa` -> `raw` -> `off`) on the active viewer session.
---@param session table|nil
function M.cycle_diff(session)
  session = session or active_session
  if not session or session.closing then
    return
  end
  cycle_diff_mode(session)
  update_loc_tracking(session, current_side(session))
end

--- Toggle full-line opposite highlight on the active viewer session.
---@param session table|nil
function M.toggle_opposite_highlight(session)
  session = session or active_session
  if not session or session.closing then
    return
  end
  session.loc_line_hl = not session.loc_line_hl
  update_loc_tracking(session, current_side(session))
end

--- Toggle `clean` / `raw` loc display mode on the active viewer session.
---@param session table|nil
function M.toggle_loc_mode(session)
  session = session or active_session
  if not session or session.closing then
    return
  end
  session.view_mode = session.view_mode == "clean" and "raw" or "clean"
  M.render_pair(session)
end

--- Jump to matched Op / hunk in the opposite pass pane.
function M.jump_match()
  local session = active_session
  if not session or session.closing then
    return
  end
  jump_to_match(session, current_side(session))
end

--- Cycle matched Ops in the opposite pass pane (`delta = 1` or `-1`).
---@param delta integer
function M.cycle_match(delta)
  local session = active_session
  if not session or session.closing then
    return
  end
  cycle_opposite_match(session, current_side(session), delta)
end

--- Open the focused Before/After Op evolution popup for the current line.
function M.peek_evolution()
  local session = active_session
  if not session or session.closing then
    return
  end
  peek_op_evolution(session, current_side(session))
end

--- Jump to next/previous structural diff hunk (`delta = 1` or `-1`).
---@param delta integer
function M.jump_hunk(delta)
  local session = active_session
  if not session or session.closing then
    return
  end
  jump_diff_hunk(session, current_side(session), delta)
end

--- Attach user-configured buffer-local keymaps and cursor autocmds to an IR comparison pane.
---@param session table
---@param bufnr integer
---@param side "left"|"right"
local function setup_ir_buffer_bindings(session, bufnr, side)
  local km = (session.keymaps ~= false and type(session.keymaps) == "table") and session.keymaps.viewer or nil
  if type(km) == "table" then
    local win_fn = function()
      return side == "left" and session.left_win or session.right_win
    end
    bind_opt(bufnr, km.jump_match, function() jump_to_match(session, side) end, "MLIR Lens: jump to matched Op in opposite pass")
    bind_opt(bufnr, km.next_match, function() cycle_opposite_match(session, side, 1) end, "MLIR Lens: next matched Op in opposite pass")
    bind_opt(bufnr, km.prev_match, function() cycle_opposite_match(session, side, -1) end, "MLIR Lens: previous matched Op in opposite pass")
    bind_opt(bufnr, km.peek_evolution, function() peek_op_evolution(session, side) end, "MLIR Lens: peek Op/hunk before/after evolution")
    bind_opt(bufnr, km.next_pass, function() M.step_pass(1) end, "MLIR Lens: next pass pair")
    bind_opt(bufnr, km.prev_pass, function() M.step_pass(-1) end, "MLIR Lens: previous pass pair")
    bind_opt(bufnr, km.next_hunk, function() jump_diff_hunk(session, side, 1) end, "MLIR Lens: next diff hunk")
    bind_opt(bufnr, km.prev_hunk, function() jump_diff_hunk(session, side, -1) end, "MLIR Lens: previous diff hunk")
    bind_opt(bufnr, km.goto_def, function() ir_nav.goto_def(bufnr, win_fn()) end, "MLIR Lens: go to SSA/symbol definition in scope")
    bind_opt(bufnr, km.next_use, function() ir_nav.jump_use(bufnr, win_fn(), 1) end, "MLIR Lens: next SSA/symbol occurrence")
    bind_opt(bufnr, km.prev_use, function() ir_nav.jump_use(bufnr, win_fn(), -1) end, "MLIR Lens: previous SSA/symbol occurrence")
    bind_opt(bufnr, km.cycle_diff, function() M.cycle_diff(session) end, "MLIR Lens: cycle diff mode (ssa / raw / off)")
    bind_opt(bufnr, km.toggle_opposite_hl, function() M.toggle_opposite_highlight(session) end, "MLIR Lens: toggle full-line opposite highlight")
    bind_opt(bufnr, km.toggle_clean, function() M.toggle_clean(session) end, "MLIR Lens: toggle clean conceal of types, attrs & locs")
    bind_opt(bufnr, km.toggle_loc_mode, function() M.toggle_loc_mode(session) end, "MLIR Lens: toggle clean/raw loc mode")
    bind_opt(bufnr, km.slice_forward, function() ir_nav.toggle_slice(bufnr, win_fn(), "forward") end, "MLIR Lens: forward dataflow slice (downward uses)")
    bind_opt(bufnr, km.slice_backward, function() ir_nav.toggle_slice(bufnr, win_fn(), "backward") end, "MLIR Lens: backward dataflow slice (upward producers)")
    bind_opt(bufnr, km.toggle_sidebar, function() M.toggle_sidebar(session) end, "MLIR Lens: toggle pass sidebar visibility")
    bind_opt(bufnr, km.reload, function() M.reload() end, "MLIR Lens: reload dump")
    bind_opt(bufnr, km.clear_slice, function()
      ir_nav.clear_slice(bufnr)
      vim.cmd("nohlsearch")
    end, "MLIR Lens: clear dataflow slice and search highlight")
    bind_opt(bufnr, km.close, function() M.close() end, "MLIR Lens: close viewer")
  end

  vim.api.nvim_create_autocmd({ "CursorMoved", "BufEnter" }, {
    group = AUGROUP,
    buffer = bufnr,
    callback = function()
      if active_session == session then
        local winid = side == "left" and session.left_win or session.right_win
        update_loc_tracking(session, side)
        ir_nav.update_word_highlights(bufnr, winid)
      end
    end,
  })

  vim.api.nvim_create_autocmd("BufLeave", {
    group = AUGROUP,
    buffer = bufnr,
    callback = function()
      ir_nav.clear_word_highlights(bufnr)
    end,
  })
end

--- Materialize a pass snapshot into a `.mlir` cache file and load it into `winid`.
--- Using a real `.mlir` file inside the workspace lets `mlir-lsp-server` attach naturally.
---@param session table
---@param winid integer
---@param side "left"|"right"
---@param entry MlirLensEntry
---@return integer bufnr
local function load_pass_into_win(session, winid, side, entry)
  local analysis = parser.ensure_analysis(entry, session.data)
  local lines = session.view_mode == "clean" and analysis.clean_lines or analysis.raw_lines
  local mode_suffix = session.view_mode == "clean" and "clean" or "raw"

  local fname = string.format(
    "%s/%s_%03d_%s_%s.mlir",
    session.cache_dir,
    side,
    entry.index,
    safe_filename(entry.name),
    mode_suffix
  )
  vim.fn.writefile(lines, fname)
  table.insert(session.cache_files, fname)

  local prev_buf = side == "left" and session.left_buf or session.right_buf
  local bufnr = nil

  vim.api.nvim_win_call(winid, function()
    vim.cmd("silent! diffoff")
    vim.cmd("silent keepalt edit! " .. vim.fn.fnameescape(fname))
    bufnr = vim.api.nvim_get_current_buf()
    vim.bo[bufnr].buflisted = false
    vim.bo[bufnr].swapfile = false
    vim.bo[bufnr].bufhidden = "wipe"
    vim.bo[bufnr].readonly = true
    vim.bo[bufnr].modifiable = false
    vim.bo[bufnr].filetype = "mlir"

    vim.wo[winid].number = true
    vim.wo[winid].signcolumn = "yes:2"
    vim.wo[winid].cursorline = true
    vim.wo[winid].wrap = false
  end)

  update_pane_winbar(session, side, nil)

  if prev_buf and prev_buf ~= bufnr and vim.api.nvim_buf_is_valid(prev_buf) then
    ir_nav.drop_cache(prev_buf)
    pcall(vim.api.nvim_buf_delete, prev_buf, { force = true })
  end

  vim.b[bufnr].mlir_lens_managed = true

  if session.view_mode == "raw" then
    conceal.apply_raw_conceal(bufnr, winid, session.raw_conceal)
  else
    conceal.clear(bufnr)
  end
  conceal.apply_type_conceal(bufnr, winid, session.hide_types, {
    min_type_len = session.type_min_len,
    min_attr_len = session.attr_min_len,
    hide_locs = false,
  })

  setup_ir_buffer_bindings(session, bufnr, side)
  return bufnr
end

--- Render both Left and Right IR panes for `session.left_idx` and `session.right_idx`.
---@param session table
function M.render_pair(session)
  if not session or session.closing then
    return
  end
  local left_entry = session.data.passes[session.left_idx]
  local right_entry = session.data.passes[session.right_idx]
  if not left_entry or not right_entry then
    return
  end

  -- Clean up previous pair's cache files before writing the new pair
  cleanup_cache(session)
  vim.fn.mkdir(session.cache_dir, "p")

  local cur_win = vim.api.nvim_get_current_win()
  session.left_buf = load_pass_into_win(session, session.left_win, "left", left_entry)
  session.right_buf = load_pass_into_win(session, session.right_win, "right", right_entry)

  sync_diff_mode(session)
  render_sidebar(session)

  if vim.api.nvim_win_is_valid(cur_win) then
    vim.api.nvim_set_current_win(cur_win)
  end

  -- Trigger immediate loc highlight for the active IR side
  if cur_win == session.right_win then
    update_loc_tracking(session, "right")
  else
    update_loc_tracking(session, "left")
  end
end

--- Get the `MlirLensEntry` under the cursor in the sidebar.
---@param session table
---@return MlirLensEntry|nil
local function sidebar_pass_under_cursor(session)
  if not session.sidebar_win or not vim.api.nvim_win_is_valid(session.sidebar_win) then
    return nil
  end
  local lnum = vim.api.nvim_win_get_cursor(session.sidebar_win)[1]
  local idx = lnum - (session.sidebar_header_lines or 0)
  if idx < 1 or idx > #(session.sidebar_entries or {}) then
    return nil
  end
  return session.sidebar_entries[idx]
end

--- Step to the next/previous pass in the pipeline (`]p` / `[p`).
---@param delta integer +1 or -1
function M.step_pass(delta)
  local session = active_session
  if not session then
    return
  end
  local list = visible_passes(session)
  if #list == 0 then
    return
  end
  local pos = 1
  for i, p in ipairs(list) do
    if p.index == session.right_idx then
      pos = i
      break
    end
  end
  local next_pos = math.max(1, math.min(#list, pos + delta))
  local target = list[next_pos]
  if not target or target.index == session.right_idx then
    return
  end
  session.right_idx = target.index
  if not session.pinned_left then
    session.left_idx = prev_pass_idx(session, target.index)
  end
  M.render_pair(session)
end

--- Configure user-provided sidebar keybindings.
---@param session table
local function setup_sidebar_bindings(session)
  local km = (session.keymaps ~= false and type(session.keymaps) == "table") and session.keymaps.sidebar or nil
  if type(km) ~= "table" then
    return
  end
  local buf = session.sidebar_buf

  bind_opt(buf, km.select, function()
    local entry = sidebar_pass_under_cursor(session)
    if not entry then
      return
    end
    session.right_idx = entry.index
    if not session.pinned_left then
      session.left_idx = prev_pass_idx(session, entry.index)
    end
    M.render_pair(session)
  end, "MLIR Lens: compare selected pass")

  bind_opt(buf, km.pin_base, function()
    local entry = sidebar_pass_under_cursor(session)
    if not entry then
      return
    end
    if session.pinned_left and session.left_idx == entry.index then
      session.pinned_left = false
      session.left_idx = prev_pass_idx(session, session.right_idx)
    else
      session.pinned_left = true
      session.left_idx = entry.index
    end
    M.render_pair(session)
  end, "MLIR Lens: pin/unpin base pass [A]")

  bind_opt(buf, km.filter_unchanged, function()
    session.hide_unchanged = not session.hide_unchanged
    render_sidebar(session)
  end, "MLIR Lens: filter unchanged passes")

  bind_opt(buf, km.cycle_diff, function() M.cycle_diff(session) end, "MLIR Lens: cycle diff mode (ssa / raw / off)")
  bind_opt(buf, km.toggle_opposite_hl, function() M.toggle_opposite_highlight(session) end, "MLIR Lens: toggle full-line opposite highlight")
  bind_opt(buf, km.toggle_clean, function() M.toggle_clean(session) end, "MLIR Lens: toggle clean conceal of types, attrs & locs")
  bind_opt(buf, km.toggle_loc_mode, function() M.toggle_loc_mode(session) end, "MLIR Lens: toggle clean/raw loc mode")
  bind_opt(buf, km.toggle_sidebar, function() M.toggle_sidebar(session) end, "MLIR Lens: toggle pass sidebar visibility")
  bind_opt(buf, km.reload, function() M.reload() end, "MLIR Lens: reload dump")
  bind_opt(buf, km.close, function() M.close() end, "MLIR Lens: close viewer")
end

--- Toggle the left Pass Sidebar window open or closed without losing state.
---@param session table|nil
function M.toggle_sidebar(session)
  session = session or active_session
  if not session or session.closing then
    return
  end
  if session.sidebar_win and vim.api.nvim_win_is_valid(session.sidebar_win) then
    -- Hide sidebar and equalize the two IR panes to use the full width
    pcall(vim.api.nvim_win_close, session.sidebar_win, true)
    session.sidebar_win = nil
    if session.left_win and vim.api.nvim_win_is_valid(session.left_win) then
      vim.api.nvim_win_call(session.left_win, function()
        vim.cmd("wincmd =")
      end)
    end
  else
    -- Re-open sidebar on the far left of the viewer tabpage
    if not session.sidebar_buf or not vim.api.nvim_buf_is_valid(session.sidebar_buf) then
      session.sidebar_buf = vim.api.nvim_create_buf(false, true)
      vim.bo[session.sidebar_buf].buftype = "nofile"
      vim.bo[session.sidebar_buf].bufhidden = "hide"
      vim.bo[session.sidebar_buf].buflisted = false
      vim.bo[session.sidebar_buf].swapfile = false
      vim.bo[session.sidebar_buf].modifiable = false
      vim.bo[session.sidebar_buf].filetype = "mlir_lens_list"
      setup_sidebar_bindings(session)
    end
    vim.cmd("topleft vertical " .. tostring(session.sidebar_width) .. "split")
    local win = vim.api.nvim_get_current_win()
    vim.api.nvim_win_set_buf(win, session.sidebar_buf)
    vim.wo[win].number = false
    vim.wo[win].relativenumber = false
    vim.wo[win].signcolumn = "no"
    vim.wo[win].cursorline = true
    vim.wo[win].wrap = false
    vim.wo[win].winfixwidth = true
    session.sidebar_win = win
    render_sidebar(session)
  end
end

--- Close the currently active MLIR Pass viewer tab and clean up cache files.
function M.close()
  local session = active_session
  if not session then
    return
  end
  session.closing = true
  active_session = nil

  vim.api.nvim_clear_autocmds({ group = AUGROUP })

  if session.tabpage and vim.api.nvim_tabpage_is_valid(session.tabpage) then
    if #vim.api.nvim_list_tabpages() > 1 then
      local tabnr = vim.api.nvim_tabpage_get_number(session.tabpage)
      pcall(vim.cmd, "silent! tabclose " .. tabnr)
    else
      pcall(vim.cmd, "silent! diffoff!")
      pcall(vim.cmd, "silent! only")
      pcall(vim.cmd, "enew")
    end
  end

  if session.sidebar_buf and vim.api.nvim_buf_is_valid(session.sidebar_buf) then
    pcall(vim.api.nvim_buf_delete, session.sidebar_buf, { force = true })
  end

  cleanup_cache(session)
end

--- Reload the current dump source from disk while keeping current pass selection when possible.
function M.reload()
  local session = active_session
  if not session then
    vim.notify("mlir-lens: No active session to reload", vim.log.levels.WARN)
    return
  end
  local data, err = parser.load(session.source, session.parser_opts)
  if not data then
    vim.notify("mlir-lens: " .. tostring(err), vim.log.levels.ERROR)
    return
  end
  session.data = data
  session.warned_no_locs = false
  local count = #data.passes
  session.right_idx = math.min(session.right_idx, count)
  session.left_idx = math.min(session.left_idx, count)
  M.render_pair(session)
  vim.notify(string.format("mlir-lens: Reloaded %d passes", count), vim.log.levels.INFO)
end

--- Open an MLIR pass dump file or tree-dir in a dedicated tabpage.
---@param path string
---@param config table
---@return table|nil
function M.open(path, config)
  local parser_opts = {
    eager_diff_limit = config.eager_diff_limit,
    max_dense_bytes = config.max_dense_bytes,
    max_resource_bytes = config.max_resource_bytes,
    lru_max = config.lru_max,
  }
  local data, err = parser.load(path, parser_opts)
  if not data then
    vim.notify("mlir-lens: " .. tostring(err), vim.log.levels.ERROR)
    return nil
  end

  -- Close existing session if one is open
  if active_session then
    M.close()
  end

  M.setup_highlights()

  local initial_right = math.min(2, #data.passes)
  local initial_left = 1

  -- Open in a new tabpage so the user's current coding layout stays untouched.
  -- Immediately delete the empty placeholder buffer created by `tabnew` so no stray
  -- `[No Name]` buffers pollute the user's bufferline.
  vim.cmd("tabnew")
  local placeholder_buf = vim.api.nvim_get_current_buf()
  local tabpage = vim.api.nvim_get_current_tabpage()
  local sidebar_win = vim.api.nvim_get_current_win()
  local sidebar_buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_win_set_buf(sidebar_win, sidebar_buf)
  if vim.api.nvim_buf_is_valid(placeholder_buf) and placeholder_buf ~= sidebar_buf then
    pcall(vim.api.nvim_buf_delete, placeholder_buf, { force = true })
  end

  vim.bo[sidebar_buf].buftype = "nofile"
  vim.bo[sidebar_buf].bufhidden = "hide"
  vim.bo[sidebar_buf].buflisted = false
  vim.bo[sidebar_buf].swapfile = false
  vim.bo[sidebar_buf].modifiable = false
  vim.bo[sidebar_buf].filetype = "mlir_lens_list"

  local sidebar_width = config.sidebar_width or 40
  vim.wo[sidebar_win].number = false
  vim.wo[sidebar_win].relativenumber = false
  vim.wo[sidebar_win].signcolumn = "no"
  vim.wo[sidebar_win].cursorline = true
  vim.wo[sidebar_win].wrap = false
  vim.wo[sidebar_win].winfixwidth = true

  -- Create Left (Before) and Right (After) panes
  vim.cmd("rightbelow vsplit")
  local left_win = vim.api.nvim_get_current_win()
  vim.cmd("rightbelow vsplit")
  local right_win = vim.api.nvim_get_current_win()

  vim.api.nvim_win_set_width(sidebar_win, sidebar_width)

  local session = {
    source = data.source,
    data = data,
    parser_opts = parser_opts,
    tabpage = tabpage,
    sidebar_win = sidebar_win,
    sidebar_buf = sidebar_buf,
    sidebar_width = sidebar_width,
    left_win = left_win,
    right_win = right_win,
    left_buf = nil,
    right_buf = nil,
    left_idx = initial_left,
    right_idx = initial_right,
    pinned_left = false,
    keymaps = config.keymaps,
    hide_unchanged = config.hide_unchanged == true,
    diff_mode = config.diff_mode or "ssa",
    loc_line_hl = config.loc_line_hl == true,
    hide_types = config.hide_types ~= false,
    type_min_len = config.type_min_len or 12,
    attr_min_len = config.attr_min_len or 12,
    max_loc_signs = config.max_loc_signs or 20,
    max_diff_lines = config.max_diff_lines or 50000,
    ssa_hunks = {},
    view_mode = config.default_mode or "clean",
    raw_conceal = config.raw_conceal ~= false,
    cache_dir = resolve_cache_dir(data.source, config.cache_dir),
    cache_files = {},
    warned_no_locs = false,
    closing = false,
  }

  active_session = session
  setup_sidebar_bindings(session)

  -- Clean up cache automatically if user manually closes the tabpage
  vim.api.nvim_create_autocmd("TabClosed", {
    group = AUGROUP,
    callback = function()
      if active_session == session and not vim.api.nvim_tabpage_is_valid(session.tabpage) then
        active_session = nil
        cleanup_cache(session)
      end
    end,
  })

  M.render_pair(session)
  vim.api.nvim_set_current_win(sidebar_win)
  return session
end

--- Return active session (primarily for inspection and automated tests).
---@return table|nil
function M.get_session()
  return active_session
end

return M
