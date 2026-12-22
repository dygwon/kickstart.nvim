-- debug_python.lua
--
-- Python debugging with debugpy, on top of kickstart/plugins/debug.lua
-- (which provides nvim-dap, nvim-dap-ui and the keymaps):
--
--   <leader>b  toggle breakpoint      <F5>  start / continue
--   <leader>B  conditional breakpoint  <F2>  step over
--   <F7>       toggle the DAP UI       <F1>  step into
--                                      <F3>  step out
--
-- The program runs under the right interpreter for the current file:
--   * a PEP 723 script (`# /// script` header) runs in its own uv env, the
--     same one `uv run --script` uses, synced first if needed;
--   * any other file runs in the uv project env (`.venv`), else `python3`.

local dap = require 'dap'

-- debugpy itself lives in Mason's venv (see ensure_installed in
-- kickstart/plugins/debug.lua). The program being debugged does not need
-- debugpy installed: the adapter injects it.
local debugpy_python = vim.fs.joinpath(vim.fn.stdpath 'data', 'mason', 'packages', 'debugpy', 'venv', 'bin', 'python')

dap.adapters.python = {
  type = 'executable',
  command = debugpy_python,
  args = { '-m', 'debugpy.adapter' },
}

local function is_uv_script(path)
  local ok, lines = pcall(vim.fn.readfile, path)
  if not ok then return false end
  for _, line in ipairs(lines) do
    if line:match '^# /// script%s*$' then return true end
  end
  return false
end

-- Run `cmd` asynchronously; call `on_done(stdout)` on success, or notify and
-- call `on_done(nil)` on failure.
local function run(cmd, on_done)
  vim.system(cmd, { text = true }, function(result)
    vim.schedule(function()
      if result.code == 0 then
        on_done(vim.trim(result.stdout))
      else
        vim.notify(table.concat(cmd, ' ') .. ' failed:\n' .. result.stderr, vim.log.levels.ERROR)
        on_done(nil)
      end
    end)
  end)
end

-- Resolve the interpreter without blocking the editor: nvim-dap waits on the
-- returned coroutine until we resume it with the path (or dap.ABORT).
local function resolve_python()
  local file = vim.fn.expand '%:p'
  return coroutine.create(function(dap_run_co)
    local function finish(path) coroutine.resume(dap_run_co, path or dap.ABORT) end

    if vim.fn.executable 'uv' == 0 then return finish 'python3' end

    if is_uv_script(file) then
      -- `uv python find --script` falls back to the project env until the
      -- script env exists, so sync first. A no-op once it is up to date;
      -- the first sync of a heavy script (e.g. vllm) can take minutes.
      vim.notify('uv: syncing script env for ' .. vim.fn.fnamemodify(file, ':t') .. '...')
      run({ 'uv', 'sync', '--script', file }, function(ok)
        if not ok then return finish(nil) end
        run({ 'uv', 'python', 'find', '--script', file }, finish)
      end)
    else
      run({ 'uv', 'python', 'find' }, function(path) finish(path or 'python3') end)
    end
  end)
end

-- Remembered between runs so restarting a session doesn't mean retyping.
local last_args = ''

dap.configurations.python = {
  {
    type = 'python',
    request = 'launch',
    name = 'Python: current file',
    program = '${file}',
    args = function()
      last_args = vim.fn.input('Args: ', last_args)
      return require('dap.utils').splitstr(last_args)
    end,
    python = resolve_python,
    cwd = '${workspaceFolder}',
    -- Let breakpoints and step-into reach library code (vllm, torch,
    -- transformers), not just files in this project.
    justMyCode = false,
    -- Program output (and stdin) goes to a terminal split; logs show up there.
    console = 'integratedTerminal',
  },
}
