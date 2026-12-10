-- Oil-like editing for the builtin directory browser (:h dir).
--
-- The listing is a regular, editable buffer. :w applies the changes to the
-- filesystem (after confirmation):
--   * delete a line          -> delete file/directory
--   * change a line          -> rename ("sub/name" or "../name" moves)
--   * add a line             -> create a file, a trailing "/" creates a directory
--                               (intermediate directories like "a/b/c.txt" are created)
--   * move a line (dd p)     -> no change
--
-- Keymaps like oil: <CR> open, <C-s> vsplit, <C-h> split, <C-t> tab,
-- <C-l> reload, - parent directory, _ global cwd.

local api = vim.api

local M = {}

local ns = api.nvim_create_namespace('dir_edit')
local group = api.nvim_create_augroup('dir_edit', { clear = true })

--- buf -> extmark id -> original line
---@type table<integer, table<integer, string>>
local originals = {}

---@param buf integer
---@return boolean
local function is_listing(buf)
  return api.nvim_buf_is_valid(buf) and vim.b[buf].nvim_dir ~= nil
end

---@param line string
---@return string name, boolean is_dir
local function parse(line)
  line = vim.trim(line):gsub('%z', '\n')
  local name = line:gsub('/+$', '')
  return name, name ~= line
end

---@param dir string
---@param name string
---@return string
local function resolve(dir, name)
  return vim.fs.normalize(vim.fs.abspath(name, { cwd = dir }))
end

---@param dir string
---@param path string
---@return string
local function relative(dir, path)
  return vim.fs.relpath(dir, path) or path
end

local function reload_all()
  local dir = require('nvim.dir')
  for _, buf in ipairs(api.nvim_list_bufs()) do
    if is_listing(buf) and not vim.bo[buf].modified then
      dir._reload(buf)
    end
  end
end

---@param buf integer
local function make_editable(buf)
  if not is_listing(buf) then
    return
  end
  vim.bo[buf].readonly = false
  vim.bo[buf].modifiable = true
  vim.bo[buf].buftype = 'acwrite'

  -- Drop the undo history so `u` cannot jump back to a stale listing.
  local lines = api.nvim_buf_get_lines(buf, 0, -1, true)
  vim.bo[buf].undolevels = -1
  api.nvim_buf_set_lines(buf, 0, -1, true, lines)
  vim.bo[buf].undolevels = -123456

  api.nvim_buf_clear_namespace(buf, ns, 0, -1)
  local marks = {}
  for row, line in ipairs(lines) do
    if line ~= '' then
      marks[api.nvim_buf_set_extmark(buf, ns, row - 1, 0, { invalidate = true })] = line
    end
  end
  originals[buf] = marks
  vim.bo[buf].modified = false

  -- "R" is Replace mode in an editable buffer, reload is on <C-l>.
  pcall(vim.keymap.del, 'n', 'R', { buffer = buf })
end

---@class dir_edit.Op
---@field kind 'delete'|'move'|'create'
---@field path string
---@field dest? string
---@field dir boolean

---@param buf integer
---@return dir_edit.Op[]? ops, string? err
local function compute_ops(buf)
  local dir = api.nvim_buf_get_name(buf)
  local marks = originals[buf] or {}

  local ids_by_row = {} ---@type table<integer, integer[]>
  for _, mark in ipairs(api.nvim_buf_get_extmarks(buf, ns, 0, -1, { details = true })) do
    local id, row, details = mark[1], mark[2], mark[4]
    if marks[id] and not details.invalid then
      ids_by_row[row] = ids_by_row[row] or {}
      table.insert(ids_by_row[row], id)
    end
  end

  local kept = {} ---@type table<integer, boolean>
  local created = {} ---@type string[]
  local moved = {} ---@type [string, string][]
  for row, line in ipairs(api.nvim_buf_get_lines(buf, 0, -1, true)) do
    local text = vim.trim(line)
    if text ~= '' then
      local ids = ids_by_row[row - 1] or {}
      local keep = ids[1]
      for _, id in ipairs(ids) do
        if marks[id] == text then
          keep = id
        end
      end
      if keep then
        kept[keep] = true
        if marks[keep] ~= text then
          table.insert(moved, { marks[keep], text })
        end
      else
        table.insert(created, text)
      end
    end
  end

  local deleted = {} ---@type table<string, boolean>
  for id, orig in pairs(marks) do
    if not kept[id] then
      deleted[orig] = true
    end
  end
  -- Deleted and pasted again (dd/p) is not a change.
  created = vim.tbl_filter(function(text)
    if deleted[text] then
      deleted[text] = nil
      return false
    end
    return true
  end, created)

  local ops = {} ---@type dir_edit.Op[]
  local targets = {} ---@type table<string, boolean>
  local function add_target(path)
    if targets[path] then
      return 'duplicate target: ' .. relative(dir, path)
    end
    targets[path] = true
  end

  for _, orig in ipairs(vim.tbl_keys(deleted)) do
    local name, is_dir = parse(orig)
    table.insert(ops, { kind = 'delete', path = resolve(dir, name), dir = is_dir })
  end
  for _, pair in ipairs(moved) do
    local from, is_dir = parse(pair[1])
    local to = parse(pair[2])
    local src, dest = resolve(dir, from), resolve(dir, to)
    if src ~= dest then
      local err = add_target(dest)
      if err then
        return nil, err
      end
      table.insert(ops, { kind = 'move', path = src, dest = dest, dir = is_dir })
    end
  end
  for _, text in ipairs(created) do
    local name, is_dir = parse(text)
    local path = resolve(dir, name)
    local err = add_target(path)
    if err then
      return nil, err
    end
    table.insert(ops, { kind = 'create', path = path, dir = is_dir })
  end

  local order = { delete = 1, move = 2, create = 3 }
  table.sort(ops, function(a, b)
    if a.kind ~= b.kind then
      return order[a.kind] < order[b.kind]
    end
    return a.path < b.path
  end)
  return ops
end

---@param dir string
---@param ops dir_edit.Op[]
---@return boolean
local function confirm(dir, ops)
  local lines = {}
  for _, op in ipairs(ops) do
    local name = relative(dir, op.path) .. (op.dir and '/' or '')
    if op.kind == 'delete' then
      table.insert(lines, '  DELETE  ' .. name)
    elseif op.kind == 'move' then
      table.insert(lines, '  MOVE    ' .. name .. ' -> ' .. relative(dir, op.dest) .. (op.dir and '/' or ''))
    else
      table.insert(lines, '  CREATE  ' .. name)
    end
  end
  local msg = 'Apply changes?\n\n' .. table.concat(lines, '\n')
  return vim.fn.confirm(msg, '&Yes\n&No', 2) == 1
end

---@param op dir_edit.Op
local function apply(op)
  local uv = vim.uv
  if op.kind == 'delete' then
    vim.fs.rm(op.path, { recursive = op.dir })
  elseif op.kind == 'move' then
    if uv.fs_lstat(op.dest) then
      error('already exists: ' .. op.dest, 0)
    end
    vim.fn.mkdir(vim.fs.dirname(op.dest), 'p')
    assert(uv.fs_rename(op.path, op.dest))
  elseif op.dir then
    if uv.fs_lstat(op.path) then
      error('already exists: ' .. op.path, 0)
    end
    vim.fn.mkdir(op.path, 'p')
  else
    vim.fn.mkdir(vim.fs.dirname(op.path), 'p')
    local fd = assert(uv.fs_open(op.path, 'wx', tonumber('644', 8)))
    uv.fs_close(fd)
  end
end

---@param buf integer
local function write(buf)
  local dir = api.nvim_buf_get_name(buf)
  local ops, err = compute_ops(buf)
  if not ops then
    vim.notify('dir: ' .. err, vim.log.levels.ERROR)
    return
  end
  if #ops == 0 then
    vim.bo[buf].modified = false
    return
  end
  if not confirm(dir, ops) then
    return
  end

  for _, op in ipairs(ops) do
    local ok, apply_err = pcall(apply, op)
    if not ok then
      vim.notify(('dir: %s %s failed: %s'):format(op.kind, op.path, apply_err), vim.log.levels.ERROR)
      break
    end
  end
  vim.bo[buf].modified = false
  reload_all()
end

---@return string?
local function entry_path()
  local name = parse(api.nvim_get_current_line())
  if name ~= '' then
    return resolve(api.nvim_buf_get_name(0), name)
  end
end

---@param buf integer
local function set_keymaps(buf)
  local function map(lhs, rhs, desc)
    vim.keymap.set('n', lhs, rhs, { buffer = buf, desc = desc })
  end
  -- Mapping the <Plug> targets suppresses the netrw-like "a"/"o" mappings.
  map('<C-s>', '<Plug>(nvim-dir-vsplit)', 'Open entry in a vertical split')
  map('<C-h>', '<Plug>(nvim-dir-split)', 'Open entry in a horizontal split')
  map('<C-l>', '<Plug>(nvim-dir-reload)', 'Reload directory')
  map('<C-t>', function()
    local path = entry_path()
    if path then
      vim.cmd.tabedit(vim.fn.fnameescape(path))
    end
  end, 'Open entry in a new tab')
  map('_', function()
    vim.cmd.edit(vim.fn.fnameescape(vim.fn.getcwd(-1, -1)))
  end, 'Open global working directory')
end

local icon_ns = api.nvim_create_namespace('dir_edit.icons')

---@param buf integer
local function update_icons(buf)
  if not _G.MiniIcons or not is_listing(buf) then
    return
  end
  api.nvim_buf_clear_namespace(buf, icon_ns, 0, -1)
  for row, line in ipairs(api.nvim_buf_get_lines(buf, 0, -1, true)) do
    local name, is_dir = parse(line)
    if name ~= '' then
      local icon, hl = MiniIcons.get(is_dir and 'directory' or 'file', name)
      api.nvim_buf_set_extmark(buf, icon_ns, row - 1, 0, {
        virt_text = { { icon .. ' ', hl } },
        virt_text_pos = 'inline',
        right_gravity = false,
      })
    end
  end
end

function M.setup()
  vim.keymap.set('n', '-', '<Plug>(nvim-dir-up)', { desc = 'Open parent directory' })

  -- Runs after every render, while the buffer is still writable and before the
  -- default mappings are set.
  api.nvim_create_autocmd('User', {
    group = group,
    pattern = 'DirReadPost',
    callback = function()
      local buf = api.nvim_get_current_buf()
      set_keymaps(buf)
      api.nvim_clear_autocmds({ group = group, buffer = buf, event = { 'BufWriteCmd', 'TextChanged', 'TextChangedI', 'TextChangedP' } })
      api.nvim_create_autocmd('BufWriteCmd', {
        group = group,
        buffer = buf,
        callback = function(ev)
          write(ev.buf)
        end,
      })
      api.nvim_create_autocmd({ 'TextChanged', 'TextChangedI', 'TextChangedP' }, {
        group = group,
        buffer = buf,
        callback = function(ev)
          update_icons(ev.buf)
        end,
      })
      -- dir.lua makes the buffer read-only again after the event.
      vim.schedule(function()
        make_editable(buf)
        update_icons(buf)
      end)
    end,
  })

  api.nvim_create_autocmd('BufWipeout', {
    group = group,
    callback = function(ev)
      originals[ev.buf] = nil
    end,
  })
end

return M
