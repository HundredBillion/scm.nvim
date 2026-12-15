local plugin = vim.uv.cwd()
local root = vim.fn.tempname()
vim.fn.mkdir(root, 'p')
local function git(...)
  local result = vim.system(vim.list_extend({'git', '-C', root}, {...}), {text=true}):wait()
  assert(result.code == 0, result.stderr)
  return vim.trim(result.stdout)
end
git('init', '-q', '-b', 'main')
vim.fn.writefile({'before'}, root .. '/file.txt')
git('add', '.')
git('-c', 'user.name=Test', '-c', 'user.email=test@example.com', 'commit', '-qm', 'base')
local base = git('rev-parse', 'HEAD')
vim.fn.writefile({'after change'}, root .. '/file.txt')

local child = vim.fn.jobstart({vim.v.progpath, '--embed', '--headless', '-u', 'NONE', '-i', 'NONE'}, {rpc=true, cwd=root})
assert(child > 0)
local function lua(code, ...)
  return vim.rpcrequest(child, 'nvim_exec_lua', code, {...})
end

local ok, err = pcall(function()
  lua([[
    local plugin, root, base = ...
    vim.opt.rtp:prepend(plugin)
    vim.g.mapleader = ' '
    vim.o.timeoutlen = 700
    local scm = require('scm')
    scm.setup({renderer='terminal'})
    vim.keymap.set('n', '<leader>gs', scm.toggle)
    vim.cmd.edit(vim.fn.fnameescape(root .. '/file.txt'))
    require('scm.diff').open({repo=root, path='file.txt', file=root .. '/file.txt', group='changes', base=base})
  ]], plugin, root, base)
  assert(vim.wait(5000, function() return lua('return vim.b.scm_diff == true') end), 'read-only diff opens')

  local function panel_open()
    return lua([[
      for _, win in ipairs(vim.api.nvim_list_wins()) do
        if vim.bo[vim.api.nvim_win_get_buf(win)].filetype == 'scm' then return true end
      end
      return false
    ]])
  end
  local function toggle(expected, from)
    for _, key in ipairs({' ', 'g', 's'}) do
      vim.rpcrequest(child, 'nvim_input', key)
      vim.wait(40)
    end
    assert(vim.wait(1500, function() return panel_open() == expected end),
      '<leader>gs must toggle on its first attempt from ' .. from)
    assert(not lua([[return vim.api.nvim_exec2('messages', {output=true}).output:find('E21:', 1, true) ~= nil]]),
      'the shortcut must not attempt to edit a read-only buffer')
  end

  toggle(true, 'a diff with the panel closed')
  lua([[
    for _, win in ipairs(vim.api.nvim_list_wins()) do
      if vim.b[vim.api.nvim_win_get_buf(win)].scm_diff then vim.api.nvim_set_current_win(win); return end
    end
    error('opening the panel must leave the diff available')
  ]])
  toggle(false, 'a diff with the panel open')
  toggle(true, 'the diff again')
  assert(lua([[return vim.bo.filetype == 'scm']]), 'opening focuses the terminal panel')
  toggle(false, 'the panel itself')
end)
vim.fn.jobstop(child)
vim.fn.delete(root, 'rf')
assert(ok, err)
print('OK leader shortcut toggles SCM on the first attempt')
