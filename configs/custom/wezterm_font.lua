-- Discover and cache WezTerm font families, then save the selected family and
-- request a reload. :ChangeFontFamily! bypasses the cache.
local M = {}
local uv = vim.uv

---Notify the user with a consistent prefix.
---@param message string
---@param level? integer Defaults to ERROR.
local function report(message, level)
  vim.notify("WezTerm font: " .. message, level or vim.log.levels.ERROR)
end

---Read a file as bytes, preserving its original line endings.
---@param path string
---@return string? contents
---@return string? error
local function read_file(path)
  local file, err = io.open(path, "rb")
  if not file then
    return nil, err
  end
  local contents, read_err = file:read("*a")
  file:close()
  return contents, read_err
end

---Check for unsaved edits to the real config file, including symlinked paths.
---@param path string Resolved config path.
---@return boolean
local function has_modified_buffer(path)
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    local name = vim.api.nvim_buf_get_name(buf)
    if name ~= "" and (uv.fs_realpath(name) or name) == path and vim.bo[buf].modified then
      return true
    end
  end
  return false
end

---Replace the single, simple config.font assignment without losing other edits.
---The config is written to a temporary file and renamed only after validation.
---@param path string WezTerm config path.
---@param font string Selected font family.
---@return boolean? success
---@return string? error
local function save_font(path, font)
  path = uv.fs_realpath(path)
  if not path then
    return nil, "config file does not exist"
  end
  if has_modified_buffer(path) then
    return nil, "save or close the modified WezTerm config buffer first"
  end

  local original, err = read_file(path)
  if not original then
    return nil, err
  end

  -- Reject multiple or unfamiliar assignments rather than guessing which to edit.
  local lines = vim.split(original, "\n", { plain = true })
  local assignments, matches = 0, 0
  for i, line in ipairs(lines) do
    if line:match("^[ \t]*config%.font[ \t]*=") then
      assignments = assignments + 1
      local prefix, suffix = line:match("^([ \t]*config%.font[ \t]*=[ \t]*wezterm%.font%([ \t]*)['\"][^'\"]*['\"]([ \t]*%)[ \t]*\r?)$")
      if prefix then
        matches = matches + 1
        lines[i] = prefix .. string.format("%q", font) .. suffix
      end
    end
  end
  if assignments ~= 1 or matches ~= 1 then
    return nil, "expected exactly one simple config.font = wezterm.font(...) assignment; file unchanged"
  end

  local updated = table.concat(lines, "\n")
  if updated == original then
    return true
  end

  -- Write beside the config so the final rename is on the same filesystem.
  -- Preserve its permissions and handle partial writes before replacing it.
  local stat = uv.fs_stat(path)
  if not stat then
    return nil, "could not read config file permissions"
  end
  local fd, temp_or_err = uv.fs_mkstemp(path .. ".tmp.XXXXXX")
  if not fd then
    return nil, temp_or_err
  end
  local temp = temp_or_err
  local function fail(message)
    uv.fs_close(fd)
    uv.fs_unlink(temp)
    return nil, message
  end

  local ok, chmod_err = uv.fs_fchmod(fd, bit.band(stat.mode, 511))
  if not ok then
    return fail(chmod_err)
  end
  local offset = 0
  while offset < #updated do
    local written, write_err = uv.fs_write(fd, updated:sub(offset + 1), offset)
    if not written or written == 0 then
      return fail(write_err or "could not write config file")
    end
    offset = offset + written
  end
  local synced, sync_err = uv.fs_fsync(fd)
  if not synced then
    return fail(sync_err)
  end
  local closed, close_err = uv.fs_close(fd)
  if not closed then
    uv.fs_unlink(temp)
    return nil, close_err
  end

  -- Recheck disk contents and buffers in case they changed during the write.
  local current, current_err = read_file(path)
  if not current or current ~= original or has_modified_buffer(path) then
    uv.fs_unlink(temp)
    return nil, current_err or "config changed while saving; file unchanged"
  end
  local renamed, rename_err = uv.fs_rename(temp, path)
  if not renamed then
    uv.fs_unlink(temp)
    return nil, rename_err
  end
  return true
end

---Ask WezTerm to reload after the save; this does not confirm the reload.
---The matching user-var-changed handler must be loaded in .wezterm.lua.
---@return boolean? success
---@return string? error
local function request_reload()
  local has_terminal_ui = false
  for _, ui in ipairs(vim.api.nvim_list_uis()) do
    if ui.stdout_tty then
      has_terminal_ui = true
      break
    end
  end
  if not has_terminal_ui then
    return nil, "no terminal UI is attached"
  end

  -- Set a WezTerm user variable (the value is base64 for "reload").
  -- tmux requires a passthrough wrapper and doubled escape characters.
  local sequence = "\27]1337;SetUserVar=NVIM_WEZTERM_RELOAD_FONT=cmVsb2Fk\7"
  if vim.env.TMUX and vim.env.TMUX ~= "" then
    sequence = "\27Ptmux;" .. sequence:gsub("\27", "\27\27") .. "\27\\"
  end

  local sent, err = pcall(vim.api.nvim_ui_send, sequence)
  if not sent then
    return nil, err
  end
  return true
end

---Open the Telescope picker and save/reload only when a family is selected.
---@param fonts string[] Sorted font family names.
---@param config_path string WezTerm config path.
local function show_picker(fonts, config_path)
  local pickers = require "telescope.pickers"
  local finders = require "telescope.finders"
  local actions = require "telescope.actions"
  local action_state = require "telescope.actions.state"
  local conf = require("telescope.config").values

  pickers.new({}, {
    prompt_title = "WezTerm font family",
    finder = finders.new_table { results = fonts },
    sorter = conf.generic_sorter {},
    attach_mappings = function(prompt_bufnr)
      actions.select_default:replace(function()
        local selection = action_state.get_selected_entry()
        actions.close(prompt_bufnr)
        if not selection then
          return
        end
        local ok, err = save_font(config_path, selection.value)
        if not ok then
          report(err)
          return
        end
        local requested, reload_err = request_reload()
        if not requested then
          report("saved " .. selection.value .. ", but could not request reload: " .. reload_err, vim.log.levels.WARN)
          return
        end
        report("saved " .. selection.value .. " and requested a WezTerm reload", vim.log.levels.INFO)
      end)
      return true
    end,
  }):find()
end

---Load a valid cached list for this config and font directory.
---Missing, corrupt, or mismatched caches are treated as cache misses.
---@param path string Cache file path.
---@param config_path string WezTerm config path.
---@param font_dir string Font directory path.
---@return string[]? fonts
local function read_cache(path, config_path, font_dir)
  local contents = read_file(path)
  if not contents then
    return nil
  end
  local ok, cache = pcall(vim.json.decode, contents)
  if not ok or type(cache) ~= "table" or cache.version ~= 1
      or cache.config_path ~= config_path or cache.font_dir ~= font_dir
      or type(cache.fonts) ~= "table" or not vim.islist(cache.fonts) or #cache.fonts == 0 then
    return nil
  end
  for _, font in ipairs(cache.fonts) do
    if type(font) ~= "string" or font == "" then
      return nil
    end
  end
  return cache.fonts
end

---Atomically replace the cached family list after successful discovery.
---@param path string Cache file path.
---@param config_path string WezTerm config path.
---@param font_dir string Font directory path.
---@param fonts string[] Sorted font family names.
---@return boolean? success
---@return string? error
local function write_cache(path, config_path, font_dir, fonts)
  local directory = vim.fn.fnamemodify(path, ":h")
  local ok, err = pcall(vim.fn.mkdir, directory, "p")
  if not ok then
    return nil, err
  end
  local contents = vim.json.encode({ version = 1, config_path = config_path, font_dir = font_dir, fonts = fonts })
  local fd, temp_or_err = uv.fs_mkstemp(path .. ".tmp.XXXXXX")
  if not fd then
    return nil, temp_or_err
  end
  local written, write_err = uv.fs_write(fd, contents, 0)
  local closed, close_err = uv.fs_close(fd)
  if written ~= #contents or not closed then
    uv.fs_unlink(temp_or_err)
    return nil, write_err or close_err or "incomplete cache write"
  end
  local renamed, rename_err = uv.fs_rename(temp_or_err, path)
  if not renamed then
    uv.fs_unlink(temp_or_err)
    return nil, rename_err
  end
  return true
end

---Open the cached picker or discover font families through WezTerm.
---Only fonts sourced from ~/fonts are included in the picker.
---@param refresh? boolean If true, rediscover fonts instead of using the cache.
function M.select(refresh)
  local config_path = vim.fn.expand("~/.wezterm.lua")
  local font_dir = vim.fn.expand("~/fonts")
  local cache_path = vim.fn.stdpath("cache") .. "/wezterm-font-families.json"
  local executable = "wezterm"
  local command_path = config_path
  local command_font_dir = font_dir
  local windows_paths = vim.fn.has("win32") == 1

  local font_dir_stat = uv.fs_stat(font_dir)
  if not font_dir_stat or font_dir_stat.type ~= "directory" then
    report("font directory not found: " .. font_dir)
    return
  end

  if not refresh then
    local fonts = read_cache(cache_path, config_path, font_dir)
    if fonts then
      show_picker(fonts, config_path)
      return
    end
  end

  -- Windows WezTerm needs Windows paths even when Neovim runs inside WSL.
  if vim.env.WSL_DISTRO_NAME and vim.fn.executable("wezterm.exe") == 1 then
    executable = "wezterm.exe"
    windows_paths = true
    if vim.fn.executable("wslpath") ~= 1 then
      report("wslpath is required to use Windows WezTerm from WSL")
      return
    end
    local function windows_path(path)
      local converted = vim.system({ "wslpath", "-w", path }, { text = true }):wait()
      if converted.code ~= 0 then
        report("could not convert path " .. path .. ": " .. (converted.stderr or "unknown error"))
        return nil
      end
      return vim.trim(converted.stdout)
    end
    command_path = windows_path(config_path)
    command_font_dir = windows_path(font_dir)
    if not command_path or not command_font_dir then
      return
    end
  elseif vim.fn.executable(executable) ~= 1 then
    report("WezTerm executable not found")
    return
  end

  local function normalize_path(path)
    path = path:gsub("\\", "/")
    return windows_paths and path:lower() or path
  end
  local directory_prefix = normalize_path(command_font_dir):gsub("/+$", "") .. "/"

  -- Discovery runs asynchronously; UI operations must return to the main loop.
  vim.system({ executable, "--config-file", command_path, "ls-fonts", "--list-system" }, { text = true }, function(result)
    vim.schedule(function()
      if result.code ~= 0 then
        report("could not list fonts: " .. (result.stderr ~= "" and result.stderr or "unknown error"))
        return
      end
      -- WezTerm lists individual faces and system fonts. Filter by source path,
      -- then deduplicate the families so each appears once in the picker.
      local seen, fonts = {}, {}
      for line in (result.stdout or ""):gmatch("[^\r\n]+") do
        local name = line:match('^wezterm%.font%("([^"]+)"')
        local source = line:match("%s%-%-%s(.+)$")
        source = source and normalize_path(source)
        local start = source and source:find(directory_prefix, 1, true)
        local in_directory = start and (start == 1 or source:sub(start - 1, start - 1):match("%s"))
        if name and in_directory and not seen[name] then
          seen[name] = true
          table.insert(fonts, name)
        end
      end
      if #fonts == 0 then
        report("no font families found in " .. font_dir .. "; check WezTerm's font_dirs setting")
        return
      end
      table.sort(fonts)
      local saved, cache_err = write_cache(cache_path, config_path, font_dir, fonts)
      if not saved then
        report("could not cache font list: " .. tostring(cache_err), vim.log.levels.WARN)
      end
      show_picker(fonts, config_path)
    end)
  end)
end

return M
