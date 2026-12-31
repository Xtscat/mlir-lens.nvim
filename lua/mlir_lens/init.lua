-- mlir-lens.nvim: MLIR Pass Diff, IR Decluttering & Multi-GB Reader for Neovim.
-- Keybindings are strictly user-controlled: no mappings are forced onto standalone
-- `*.mlir` buffers by default, and all operations are exposed as commands and
-- `require("mlir_lens").actions.*`.

local conceal = require("mlir_lens.conceal")
local ir_nav = require("mlir_lens.ir_nav")
local stream = require("mlir_lens.stream")
local ui = require("mlir_lens.ui")

local M = {}

local FT_AUGROUP = vim.api.nvim_create_augroup("MlirLensStandaloneMlir", { clear = true })
local BIGFILE_AUGROUP = vim.api.nvim_create_augroup("MlirLensBigFileIntercept", { clear = true })

M.config = {
  sidebar_width = 40,
  default_mode = "clean", -- "clean" (strip loc noise) | "raw" (keep locs with conceal)
  raw_conceal = true, -- conceal inline/trailing loc(...) when in "raw" mode
  hide_types = true, -- conceal long types & attributes (`…`) in viewer; cursor line auto-expands
  type_min_len = 12, -- minimum length of type text before concealing (keeps `: i64`, `: f32`)
  attr_min_len = 12, -- minimum length inside `<{...}>` / `{...}` attribute dicts before concealing
  diff_mode = "ssa", -- "ssa" (ignore SSA renumbering) | "raw" (native vimdiff) | "off"
  max_loc_signs = 20, -- suppress noisy gutter signs when a coarse loc expands to > N lines
  max_diff_lines = 50000, -- BigFile guard: skip auto ssa-diff if a pass still has > N lines after weight elision
  hide_unchanged = false, -- hide passes with no structural diff
  attach_mlir_files = true, -- enable passive SSA cursor underline on standalone `*.mlir` buffers
  -- Large-file streaming & weight elision (handles 1-2 GB dumps purely in Neovim/Lua)
  auto_elide_big_mlir = true, -- intercept direct `nvim huge.mlir` (>= bigfile_bytes) via BufReadCmd
  bigfile_bytes = 5 * 1024 * 1024, -- 5 MB threshold for automatic weight elision on direct open
  eager_diff_limit = 5 * 1024 * 1024, -- 5 MB threshold above which `:MlirLens` uses lazy streaming
  max_dense_bytes = 256, -- elide `dense<...>` / `sparse<...>` payloads larger than N bytes
  max_resource_bytes = 4096, -- elide `{-# dialect_resources ... #-}` blocks larger than N bytes
  lru_max = 6, -- max number of passes kept in Lua memory in lazy mode
  cache_dir = nil, -- nil => `<dump_dir>/.mlir_lens_cache` (keeps LSP root_dir happy)

  -- Keymaps are user-defined. Set `keymaps = false` to disable all built-in mappings,
  -- or configure any action key under `sidebar`, `viewer`, and `standalone`.
  -- By default, NO keymaps are added to standalone `*.mlir` buffers, and viewer/sidebar
  -- only bind minimal panel navigation (`<CR>`, `q`, `<Esc>`).
  keymaps = {
    sidebar = {
      select = "<CR>",
      pin_base = "a",
      filter_unchanged = "f",
      reload = "r",
      close = "q",
    },
    viewer = {
      clear_slice = "<Esc>",
      close = "q",
    },
    standalone = {},
  },
}

--- Helper to bind a single optional buffer-local keymap (`false` / `nil` skips).
local function bind_opt(buf, lhs, rhs, desc)
  if type(lhs) == "string" and lhs ~= "" then
    vim.keymap.set("n", lhs, rhs, { buffer = buf, silent = true, desc = desc })
  end
end

--- Public actions table usable in user keymaps, `lazy.nvim` `keys`, or commands.
--- Works seamlessly in both `:MlirLens` viewer panes and standalone `*.mlir` buffers.
M.actions = {
  toggle_clean = function()
    local session = ui.get_session()
    local bufnr = vim.api.nvim_get_current_buf()
    if session and (bufnr == session.left_buf or bufnr == session.right_buf or bufnr == session.sidebar_buf) then
      ui.toggle_clean(session)
      return
    end
    local next_state = not vim.b[bufnr].mlir_lens_hide_clutter
    vim.b[bufnr].mlir_lens_hide_clutter = next_state
    local winid = vim.api.nvim_get_current_win()
    conceal.apply_type_conceal(bufnr, winid, next_state, {
      min_type_len = M.config.type_min_len,
      min_attr_len = M.config.attr_min_len,
      hide_locs = true,
    })
    if next_state then
      conceal.fold_definition_blocks(bufnr, winid)
    end
  end,

  slice_forward = function()
    ir_nav.toggle_slice(vim.api.nvim_get_current_buf(), vim.api.nvim_get_current_win(), "forward")
  end,

  slice_backward = function()
    ir_nav.toggle_slice(vim.api.nvim_get_current_buf(), vim.api.nvim_get_current_win(), "backward")
  end,

  clear_slice = function()
    local bufnr = vim.api.nvim_get_current_buf()
    if ir_nav.has_active_slice(bufnr) then
      ir_nav.clear_slice(bufnr)
      vim.notify("mlir-lens: Cleared dataflow slice", vim.log.levels.INFO)
    end
    vim.cmd("nohlsearch")
  end,

  goto_def = function()
    ir_nav.goto_def(vim.api.nvim_get_current_buf(), vim.api.nvim_get_current_win())
  end,

  next_use = function()
    ir_nav.jump_use(vim.api.nvim_get_current_buf(), vim.api.nvim_get_current_win(), 1)
  end,

  prev_use = function()
    ir_nav.jump_use(vim.api.nvim_get_current_buf(), vim.api.nvim_get_current_win(), -1)
  end,

  cycle_diff = function()
    ui.cycle_diff()
  end,

  toggle_opposite_hl = function()
    ui.toggle_opposite_highlight()
  end,

  toggle_loc_mode = function()
    ui.toggle_loc_mode()
  end,

  toggle_sidebar = function()
    ui.toggle_sidebar()
  end,

  next_pass = function()
    ui.step_pass(1)
  end,

  prev_pass = function()
    ui.step_pass(-1)
  end,

  next_hunk = function()
    ui.jump_hunk(1)
  end,

  prev_hunk = function()
    ui.jump_hunk(-1)
  end,

  jump_match = function()
    ui.jump_match()
  end,

  next_match = function()
    ui.cycle_match(1)
  end,

  prev_match = function()
    ui.cycle_match(-1)
  end,

  peek_evolution = function()
    ui.peek_evolution()
  end,

  reload = function()
    ui.reload()
  end,

  close = function()
    ui.close()
  end,
}

--- Attach passive SSA highlighting and any user-configured `keymaps.standalone` mappings
--- to a normal `*.mlir` buffer.
---@param bufnr integer
local function attach_standalone_mlir(bufnr)
  if not vim.api.nvim_buf_is_valid(bufnr) or vim.b[bufnr].mlir_lens_managed or vim.b[bufnr].mlir_lens_standalone then
    return
  end
  vim.b[bufnr].mlir_lens_standalone = true
  vim.b[bufnr].mlir_lens_hide_clutter = false

  local km = (M.config.keymaps ~= false and type(M.config.keymaps) == "table") and M.config.keymaps.standalone or nil
  if type(km) == "table" then
    bind_opt(bufnr, km.toggle_clean, M.actions.toggle_clean, "MLIR Lens: toggle clean conceal (types, attrs, locs)")
    bind_opt(bufnr, km.slice_forward, M.actions.slice_forward, "MLIR Lens: forward dataflow slice (downward uses)")
    bind_opt(bufnr, km.slice_backward, M.actions.slice_backward, "MLIR Lens: backward dataflow slice (upward producers)")
    bind_opt(bufnr, km.clear_slice, M.actions.clear_slice, "MLIR Lens: clear dataflow slice and search highlight")
    bind_opt(bufnr, km.goto_def, M.actions.goto_def, "MLIR Lens: go to SSA/symbol definition in scope")
    bind_opt(bufnr, km.next_use, M.actions.next_use, "MLIR Lens: next SSA/symbol occurrence")
    bind_opt(bufnr, km.prev_use, M.actions.prev_use, "MLIR Lens: previous SSA/symbol occurrence")
  end

  vim.api.nvim_create_autocmd({ "CursorMoved", "BufEnter" }, {
    group = FT_AUGROUP,
    buffer = bufnr,
    callback = function()
      if vim.api.nvim_get_current_buf() == bufnr and not vim.b[bufnr].mlir_lens_managed then
        ir_nav.update_word_highlights(bufnr, vim.api.nvim_get_current_win())
      end
    end,
  })

  vim.api.nvim_create_autocmd("BufLeave", {
    group = FT_AUGROUP,
    buffer = bufnr,
    callback = function()
      ir_nav.clear_word_highlights(bufnr)
    end,
  })

  vim.api.nvim_create_autocmd("BufWipeout", {
    group = FT_AUGROUP,
    buffer = bufnr,
    callback = function()
      ir_nav.drop_cache(bufnr)
    end,
  })
end

--- BufReadCmd handler for `*.mlir`:
---   • Files < `bigfile_bytes` load normally (editable, undo-clean, full LSP/filetype).
---   • Files >= `bigfile_bytes` (e.g. 50 MB - 2 GB dumps with weights) are stream-elided
---     BEFORE Neovim reads the raw file into memory, opening safely as readonly.
---@param ev table
local function handle_mlir_bufread(ev)
  local bufnr = ev.buf
  local fname = vim.api.nvim_buf_get_name(bufnr)
  if fname == "" then
    return
  end

  local stat = vim.uv.fs_stat(fname)
  if not stat or stat.type ~= "file" then
    vim.bo[bufnr].filetype = "mlir"
    return
  end

  local threshold = M.config.bigfile_bytes or (5 * 1024 * 1024)
  if stat.size < threshold then
    local old_ul = vim.bo[bufnr].undolevels
    vim.bo[bufnr].undolevels = -1
    vim.bo[bufnr].modifiable = true
    vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, {})
    vim.cmd("silent keepalt 0read " .. vim.fn.fnameescape(fname))
    local count = vim.api.nvim_buf_line_count(bufnr)
    if count > 1 then
      vim.api.nvim_buf_set_lines(bufnr, count - 1, count, false, {})
    end
    vim.bo[bufnr].undolevels = old_ul
    vim.bo[bufnr].modified = false
    vim.bo[bufnr].filetype = "mlir"
    vim.api.nvim_exec_autocmds("BufReadPost", { buffer = bufnr, modeline = false })
    return
  end

  local res, err = stream.read_slice_elided(fname, 0, stat.size, {
    max_dense_bytes = M.config.max_dense_bytes,
    max_resource_bytes = M.config.max_resource_bytes,
  })
  if not res then
    vim.notify("mlir-lens: Failed to stream-read " .. fname .. ": " .. tostring(err), vim.log.levels.ERROR)
    return
  end

  local old_ul = vim.bo[bufnr].undolevels
  vim.bo[bufnr].undolevels = -1
  vim.bo[bufnr].modifiable = true
  vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, res.lines)
  vim.bo[bufnr].undolevels = old_ul
  vim.bo[bufnr].modified = false
  vim.bo[bufnr].readonly = true
  vim.bo[bufnr].modifiable = false
  vim.bo[bufnr].swapfile = false
  vim.b[bufnr].mlir_lens_elided = true
  vim.bo[bufnr].filetype = "mlir"
  vim.api.nvim_exec_autocmds("BufReadPost", { buffer = bufnr, modeline = false })

  vim.notify(
    string.format(
      "mlir-lens: Stream-opened %s (%s) — elided %d weight(s) (%s), buffer set readonly",
      vim.fs.basename(fname),
      stream.format_bytes(stat.size),
      res.elided_count,
      stream.format_bytes(res.elided_bytes)
    ),
    vim.log.levels.INFO
  )
end

---@param opts table|nil
function M.setup(opts)
  opts = opts or {}
  if opts.keymaps == false then
    M.config = vim.tbl_deep_extend("force", M.config, opts)
    M.config.keymaps = false
  else
    M.config = vim.tbl_deep_extend("force", M.config, opts)
  end
  ui.setup_highlights()

  vim.api.nvim_clear_autocmds({ group = FT_AUGROUP })
  if M.config.attach_mlir_files then
    vim.api.nvim_create_autocmd("FileType", {
      group = FT_AUGROUP,
      pattern = "mlir",
      callback = function(ev)
        vim.schedule(function()
          if vim.api.nvim_buf_is_valid(ev.buf) then
            attach_standalone_mlir(ev.buf)
          end
        end)
      end,
    })
  end

  vim.api.nvim_clear_autocmds({ group = BIGFILE_AUGROUP })
  if M.config.auto_elide_big_mlir then
    vim.api.nvim_create_autocmd("BufReadCmd", {
      group = BIGFILE_AUGROUP,
      pattern = "*.mlir",
      callback = handle_mlir_bufread,
    })
  end
end

--- Resolve default target path when `:MlirLens` is called with no arguments.
---@return string|nil
local function detect_default_target()
  local cur_buf = vim.api.nvim_get_current_buf()
  local cur_name = vim.api.nvim_buf_get_name(cur_buf)
  if cur_name ~= "" and vim.fn.filereadable(cur_name) == 1 then
    local head = vim.api.nvim_buf_get_lines(cur_buf, 0, math.min(50, vim.api.nvim_buf_line_count(cur_buf)), false)
    for _, line in ipairs(head) do
      if line:match("//%s*%-%-+%s*//%s*IR Dump ") then
        return cur_name
      end
    end
  end

  local cwd = vim.fn.getcwd()
  local candidates = {
    cwd .. "/ir_dumps",
    cwd .. "/ir_dumps/after_all.mlir",
  }
  for _, c in ipairs(candidates) do
    if vim.fn.isdirectory(c) == 1 or vim.fn.filereadable(c) == 1 then
      return c
    end
  end
  return nil
end

--- Open an MLIR pass dump file (`--mlir-print-ir-after-all`) or tree-dir (`--mlir-print-ir-tree-dir`).
---@param path string|nil
function M.open(path)
  local target = (path and path ~= "") and path or detect_default_target()
  if not target then
    vim.notify(
      "mlir-lens: Provide a dump file or tree-dir path, e.g. :MlirLens ir_dumps/after_all.mlir",
      vim.log.levels.WARN
    )
    return nil
  end
  return ui.open(target, M.config)
end

function M.close()
  ui.close()
end

function M.reload()
  ui.reload()
end

function M.toggle_sidebar()
  ui.toggle_sidebar()
end

function M.get_session()
  return ui.get_session()
end

return M
