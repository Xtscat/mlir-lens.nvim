-- Streaming, O(1)-memory MLIR dump indexer and weight elider.
--
-- Handles multi-gigabyte MLIR dumps (1-2 GB+) without loading the whole file into
-- LuaJIT memory:
--   1. `index_dump_file()` scans the file in 4 MB chunks using libuv, recording only
--      each pass's byte range `{ byte_start, byte_end, byte_size }`.
--   2. `read_slice_elided()` reads a single pass slice in 1 MB chunks and elides huge
--      `dense<...>`, `sparse<...>`, and `{-# dialect_resources ... #-}` weight blobs
--      into valid MLIR (`dense_resource<__elided__>`), keeping memory usage tiny and
--      preserving 100% valid syntax for Neovim and `mlir-lsp-server`.

local M = {}

local INDEX_CHUNK_SIZE = 4 * 1024 * 1024 -- 4 MB chunks for fast pass boundary scanning
local READ_CHUNK_SIZE = 1 * 1024 * 1024 -- 1 MB chunks for streaming weight elision

--- Format byte counts cleanly for UI display (e.g. `14.2M`, `820K`).
---@param bytes integer
---@return string
function M.format_bytes(bytes)
  if bytes >= 1024 * 1024 * 1024 then
    return string.format("%.1fG", bytes / (1024 * 1024 * 1024))
  elseif bytes >= 1024 * 1024 then
    return string.format("%.1fM", bytes / (1024 * 1024))
  elseif bytes >= 1024 then
    return string.format("%.0fK", bytes / 1024)
  end
  return string.format("%dB", bytes)
end

--- Read only the first line of `filepath` (plus file size via fstat) without reading the file body.
---@param filepath string
---@return string|nil first_line, integer file_size
function M.peek_first_line(filepath)
  local fd = vim.uv.fs_open(filepath, "r", 438)
  if not fd then
    return nil, 0
  end
  local stat = vim.uv.fs_fstat(fd)
  local size = stat and stat.size or 0
  local chunk = vim.uv.fs_read(fd, math.min(4096, size), 0) or ""
  vim.uv.fs_close(fd)
  local nl = chunk:find("\n", 1, true)
  local line = nl and chunk:sub(1, nl - 1) or chunk
  line = line:gsub("\r$", "")
  return line, size
end

--- Stream-scan a file in 4 MB chunks to find all `// -----// IR Dump ...` pass boundaries.
--- Returns `{ file_size = integer, entries = { { header_line, byte_start, byte_end, byte_size }... } }`.
--- Memory usage is O(chunk_size), safe for 2 GB+ dump files.
---@param filepath string
---@param is_header_fn fun(line: string): boolean
---@return table|nil, string|nil
function M.index_dump_file(filepath, is_header_fn)
  local fd, open_err = vim.uv.fs_open(filepath, "r", 438)
  if not fd then
    return nil, tostring(open_err)
  end
  local stat = vim.uv.fs_fstat(fd)
  local file_size = stat and stat.size or 0
  if file_size == 0 then
    vim.uv.fs_close(fd)
    return { file_size = 0, entries = {} }, nil
  end

  local entries = {}
  local offset = 0
  local carry = ""
  local carry_offset = 0

  while offset < file_size do
    local to_read = math.min(INDEX_CHUNK_SIZE, file_size - offset)
    local chunk = vim.uv.fs_read(fd, to_read, offset)
    if not chunk or #chunk == 0 then
      break
    end

    -- Combine tail carry from previous chunk to avoid splitting header lines across chunk boundaries
    local buf = carry .. chunk
    local base_off = carry_offset
    local buf_len = #buf

    -- Fast scan: only inspect lines containing `//` and `IR Dump`
    local search_pos = 1
    while true do
      local hit = buf:find("IR Dump", search_pos, true)
      if not hit then
        break
      end
      -- Find line start and line end around `hit`
      local ls = hit
      while ls > 1 and buf:byte(ls - 1) ~= 10 do
        ls = ls - 1
      end
      local le = buf:find("\n", hit, true)
      if not le then
        -- Line continues into next chunk; handle via carry
        break
      end
      local line = buf:sub(ls, le - 1):gsub("\r$", "")
      if is_header_fn(line) then
        local hdr_start = base_off + (ls - 1)
        local body_start = base_off + le
        if #entries > 0 then
          local prev = entries[#entries]
          prev.byte_end = hdr_start
          prev.byte_size = math.max(0, prev.byte_end - prev.byte_start)
        end
        table.insert(entries, {
          header_line = line,
          byte_start = body_start,
          byte_end = file_size,
          byte_size = 0,
        })
      end
      search_pos = le + 1
    end

    -- Keep only the last incomplete line (bounded to 4 KB) as carry for the next chunk.
    -- Scan backward at most 4 KB from chunk end (O(1) time even on 50 MB single-line weights!).
    local scan_floor = math.max(1, buf_len - 4096)
    local last_nl = nil
    for k = buf_len, scan_floor, -1 do
      if buf:byte(k) == 10 then
        last_nl = k
        break
      end
    end
    if last_nl then
      carry = buf:sub(last_nl + 1)
      carry_offset = base_off + last_nl
    elseif buf_len <= 4096 then
      carry = buf
      carry_offset = base_off
    else
      -- Huge single line (> 4 KB without newline, e.g. dense weight tensor): not a pass header
      carry = ""
      carry_offset = base_off + buf_len
    end

    offset = offset + #chunk
  end

  vim.uv.fs_close(fd)

  if #entries > 0 then
    local last = entries[#entries]
    last.byte_end = file_size
    last.byte_size = math.max(0, last.byte_end - last.byte_start)
  end

  return {
    file_size = file_size,
    entries = entries,
  }, nil
end

--- Check if byte is a word/identifier char (used to ensure `dense<` is not part of `mydense<`).
---@param b integer|nil
---@return boolean
local function is_id_byte(b)
  if not b then
    return false
  end
  return (b >= 48 and b <= 57)
    or (b >= 65 and b <= 90)
    or (b >= 97 and b <= 122)
    or b == 95
end

--- Check if byte offset `target_pos` in `data` sits inside a `"..."` string literal
--- or after a `//` line comment on the same line.
---@param data string
---@param target_pos integer
---@return boolean
local function in_string_or_comment(data, target_pos)
  local ls = target_pos
  while ls > 1 and data:byte(ls - 1) ~= 10 do
    ls = ls - 1
  end
  local in_str = false
  local j = ls
  while j < target_pos do
    local b = data:byte(j)
    if in_str then
      if b == 92 then
        j = j + 2
      elseif b == 34 then
        in_str = false
        j = j + 1
      else
        j = j + 1
      end
    else
      if b == 34 then
        in_str = true
        j = j + 1
      elseif b == 47 and j + 1 < target_pos and data:byte(j + 1) == 47 then
        return true
      else
        j = j + 1
      end
    end
  end
  return in_str
end

--- Stream-read `[byte_start, byte_end)` from `filepath`, eliding large `dense<...>`,
--- `sparse<...>`, and `{-# ... dialect_resources ... #-}` weight blobs on the fly.
---
--- Returns `{ lines = string[], elided_count = integer, elided_bytes = integer }`.
---@param filepath string
---@param byte_start integer 0-based inclusive
---@param byte_end integer 0-based exclusive (or nil for full file)
---@param opts table|nil { max_dense_bytes = 256, max_resource_bytes = 4096 }
---@return table|nil, string|nil
function M.read_slice_elided(filepath, byte_start, byte_end, opts)
  opts = opts or {}
  local max_dense_bytes = opts.max_dense_bytes or 256
  local max_resource_bytes = opts.max_resource_bytes or 4096

  local fd, open_err = vim.uv.fs_open(filepath, "r", 438)
  if not fd then
    return nil, tostring(open_err)
  end
  local stat = vim.uv.fs_fstat(fd)
  local file_size = stat and stat.size or 0
  byte_start = math.max(0, byte_start or 0)
  byte_end = math.min(file_size, byte_end or file_size)

  -- Streaming state machine:
  --   "normal"        : copying regular IR text
  --   "dense_buf"     : inside `dense<...>` or `sparse<...>`, buffering up to `max_dense_bytes`
  --   "dense_skip"    : exceeded `max_dense_bytes`, discarding bytes until matching `>`
  --   "resource_buf"  : inside `{-# ... #-}`, buffering up to `max_resource_bytes`
  --   "resource_skip" : exceeded `max_resource_bytes`, discarding bytes until `#-}`
  local state = "normal"
  local dense_prefix = "" -- "dense" or "sparse"
  local dense_depth = 0
  local dense_in_str = false
  local dense_escape = false
  local dense_buf = {}
  local dense_bytes = 0

  local res_buf = {}
  local res_bytes = 0
  local res_tail = ""

  local elided_count = 0
  local elided_bytes = 0

  local out_chunks = {}
  local function emit(s)
    if s and #s > 0 then
      out_chunks[#out_chunks + 1] = s
    end
  end

  local pos = byte_start
  local normal_carry = "" -- small carry (<= 8 bytes) so `dense<` / `{-#` aren't split across chunks

  while pos < byte_end do
    local to_read = math.min(READ_CHUNK_SIZE, byte_end - pos)
    local chunk = vim.uv.fs_read(fd, to_read, pos)
    if not chunk or #chunk == 0 then
      break
    end
    pos = pos + #chunk
    local is_last_chunk = (pos >= byte_end)

    local data = normal_carry .. chunk
    normal_carry = ""
    local i = 1
    local n = #data

    while i <= n do
      if state == "normal" then
        -- Find next potential trigger: `dense<`, `sparse<`, or `{-#`
        local d_pos = data:find("dense<", i, true)
        local s_pos = data:find("sparse<", i, true)
        local r_pos = data:find("{-#", i, true)

        local next_pos = nil
        local trigger = nil
        if d_pos then
          next_pos, trigger = d_pos, "dense"
        end
        if s_pos and (not next_pos or s_pos < next_pos) then
          next_pos, trigger = s_pos, "sparse"
        end
        if r_pos and (not next_pos or r_pos < next_pos) then
          next_pos, trigger = r_pos, "resource"
        end

        if not next_pos then
          -- Keep last 7 bytes as carry if more chunks follow so `sparse<` / `dense<` isn't split
          if not is_last_chunk and n - i + 1 > 7 then
            emit(data:sub(i, n - 7))
            normal_carry = data:sub(n - 6, n)
          elseif not is_last_chunk then
            normal_carry = data:sub(i, n)
          else
            emit(data:sub(i, n))
          end
          break
        end

        -- Verify word boundary and ensure trigger is not inside a string or `//` comment
        if in_string_or_comment(data, next_pos) then
          emit(data:sub(i, next_pos))
          i = next_pos + 1
        elseif trigger == "dense" or trigger == "sparse" then
          local prev_b = next_pos > 1 and data:byte(next_pos - 1) or nil
          if is_id_byte(prev_b) then
            emit(data:sub(i, next_pos))
            i = next_pos + 1
          else
            emit(data:sub(i, next_pos - 1))
            state = "dense_buf"
            dense_prefix = trigger
            dense_depth = 1
            dense_in_str = false
            dense_escape = false
            dense_buf = {}
            dense_bytes = 0
            i = next_pos + #trigger + 1 -- past `<`
          end
        else
          -- `{-#` resource block
          emit(data:sub(i, next_pos - 1))
          state = "resource_buf"
          res_buf = {}
          res_bytes = 0
          res_tail = ""
          i = next_pos + 3
        end

      elseif state == "dense_buf" or state == "dense_skip" then
        -- Fast path in dense_skip when inside a huge hex string `"0x..."` or numeric list:
        -- use C-speed `string.find` to jump directly to the next `"`, `\`, `<`, or `>`.
        local hit
        if dense_in_str then
          if dense_escape then
            dense_escape = false
            if state == "dense_buf" then
              dense_buf[#dense_buf + 1] = data:sub(i, i)
            end
            dense_bytes = dense_bytes + 1
            i = i + 1
            hit = nil
          else
            hit = data:find('[\\"]', i)
            if not hit then
              local seg_len = n - i + 1
              dense_bytes = dense_bytes + seg_len
              if state == "dense_buf" then
                if dense_bytes > max_dense_bytes then
                  state = "dense_skip"
                  dense_buf = nil
                else
                  dense_buf[#dense_buf + 1] = data:sub(i, n)
                end
              end
              i = n + 1
            else
              local seg_len = hit - i + 1
              dense_bytes = dense_bytes + seg_len
              if state == "dense_buf" then
                if dense_bytes > max_dense_bytes then
                  state = "dense_skip"
                  dense_buf = nil
                else
                  dense_buf[#dense_buf + 1] = data:sub(i, hit)
                end
              end
              local b = data:byte(hit)
              if b == 92 then
                dense_escape = true
              else
                dense_in_str = false
              end
              i = hit + 1
            end
          end
        else
          hit = data:find('["<>]', i)
          if not hit then
            local seg_len = n - i + 1
            dense_bytes = dense_bytes + seg_len
            if state == "dense_buf" then
              if dense_bytes > max_dense_bytes then
                state = "dense_skip"
                dense_buf = nil
              else
                dense_buf[#dense_buf + 1] = data:sub(i, n)
              end
            end
            i = n + 1
          else
            local seg_len = hit - i + 1
            local b = data:byte(hit)
            if b == 34 then
              dense_bytes = dense_bytes + seg_len
              if state == "dense_buf" then
                if dense_bytes > max_dense_bytes then
                  state = "dense_skip"
                  dense_buf = nil
                else
                  dense_buf[#dense_buf + 1] = data:sub(i, hit)
                end
              end
              dense_in_str = true
              i = hit + 1
            elseif b == 60 then -- '<'
              dense_depth = dense_depth + 1
              dense_bytes = dense_bytes + seg_len
              if state == "dense_buf" then
                if dense_bytes > max_dense_bytes then
                  state = "dense_skip"
                  dense_buf = nil
                else
                  dense_buf[#dense_buf + 1] = data:sub(i, hit)
                end
              end
              i = hit + 1
            else -- '>'
              dense_depth = dense_depth - 1
              if dense_depth == 0 then
                dense_bytes = dense_bytes + (hit - i)
                if state == "dense_buf" and dense_bytes <= max_dense_bytes then
                  dense_buf[#dense_buf + 1] = data:sub(i, hit - 1)
                  emit(dense_prefix .. "<" .. table.concat(dense_buf) .. ">")
                else
                  elided_count = elided_count + 1
                  elided_bytes = elided_bytes + dense_bytes
                  -- Standard valid MLIR syntax accepted by mlir-opt and mlir-lsp-server
                  emit("dense_resource<__elided__>")
                end
                dense_buf = nil
                state = "normal"
                i = hit + 1
              else
                dense_bytes = dense_bytes + seg_len
                if state == "dense_buf" then
                  if dense_bytes > max_dense_bytes then
                    state = "dense_skip"
                    dense_buf = nil
                  else
                    dense_buf[#dense_buf + 1] = data:sub(i, hit)
                  end
                end
                i = hit + 1
              end
            end
          end
        end

      elseif state == "resource_buf" or state == "resource_skip" then
        local combined = res_tail .. data:sub(i)
        local close_idx = combined:find("#-}", 1, true)
        if not close_idx then
          local seg_len = n - i + 1
          res_bytes = res_bytes + seg_len
          if state == "resource_buf" then
            if res_bytes > max_resource_bytes then
              state = "resource_skip"
              res_buf = nil
            else
              res_buf[#res_buf + 1] = data:sub(i)
            end
          end
          res_tail = combined:sub(math.max(1, #combined - 1))
          i = n + 1
        else
          local consumed_in_data = close_idx + 2 - #res_tail
          local body_in_data = close_idx - 1 - #res_tail
          res_bytes = res_bytes + math.max(0, body_in_data)
          if state == "resource_buf" and res_bytes <= max_resource_bytes then
            if body_in_data > 0 then
              res_buf[#res_buf + 1] = data:sub(i, i + body_in_data - 1)
            end
            emit("{-#" .. table.concat(res_buf) .. "#-}")
          else
            elided_count = elided_count + 1
            elided_bytes = elided_bytes + res_bytes
            emit(string.format("// [elided dialect_resources: %s]", M.format_bytes(res_bytes)))
          end
          res_buf = nil
          res_tail = ""
          state = "normal"
          i = i + math.max(1, consumed_in_data)
        end
      end
    end
  end

  vim.uv.fs_close(fd)

  if normal_carry ~= "" then
    emit(normal_carry)
  end

  -- Split emitted text into lines
  local full = table.concat(out_chunks)
  local lines = vim.split(full, "\n", { plain = true })
  for idx = 1, #lines do
    if lines[idx]:sub(-1) == "\r" then
      lines[idx] = lines[idx]:sub(1, -2)
    end
  end
  -- Drop single trailing empty line caused by final `\n`
  if #lines > 1 and lines[#lines] == "" then
    lines[#lines] = nil
  end

  return {
    lines = lines,
    elided_count = elided_count,
    elided_bytes = elided_bytes,
  }, nil
end

return M
