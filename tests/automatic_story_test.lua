vim.env.XDG_CACHE_HOME, vim.env.XDG_DATA_HOME, vim.env.XDG_STATE_HOME = vim.fn.tempname(), vim.fn.tempname(), vim.fn.tempname()
vim.opt.runtimepath:prepend(vim.uv.cwd())
local Store = require('dcp.store')
local root = vim.fn.tempname()
vim.fn.mkdir(root, 'p')
local function git(...)
  local out, err = Store.git(root, {...})
  assert(out, err)
  return out
end
git('init', '-q', '-b', 'main')
git('config', 'user.name', 'Test')
git('config', 'user.email', 'test@example.com')
vim.fn.writefile({'return 1'}, root .. '/value.lua')
git('add', '.')
git('commit', '-qm', 'base')
local base = git('rev-parse', 'HEAD')
vim.fn.writefile({'return 2'}, root .. '/value.lua')

local calls, reply, clock = 0, nil, 1000
local Explainers = require('scm.review.explainers')
Explainers.ask = function(_, prompt, _, done)
  calls = calls + 1
  assert(prompt:find('value.lua', 1, true))
  reply = done
end
local Story = require('scm.automatic_story').new({now=function() return clock end})
local entry = {path=root, comparison_base=base, files={{path='value.lua', xy=' M'}}}
local current, status
local function update(manual)
  Story:update(entry, manual, function(raw, message)
    current, status = raw, message
  end)
end
local function finish()
  reply(nil, [[{"gist":"Change the return value","chapters":[{"title":"Return","calls":[{"name":"return","path":"value.lua","line":1}]}],"lines":[{"path":"value.lua","line":1,"gist":"Return the new value"}]}]])
  assert(vim.wait(60000, function() return current and not status end), tostring(status))
end
update()
assert(vim.wait(60000, function() return calls == 1 end))
update(true)
finish()
assert(calls == 1)
vim.fn.writefile({'return 3'}, root .. '/value.lua')
update()
assert(vim.wait(60000, function() return status == 'Out of date' end))
clock = clock + 3599
status = nil
update()
assert(vim.wait(60000, function() return status == 'Out of date' end))
assert(calls == 1)
clock = clock + 1
update()
assert(vim.wait(60000, function() return calls == 2 end))
finish()
vim.fn.writefile({'return 4'}, root .. '/value.lua')
update(true)
update()
assert(vim.wait(60000, function() return calls == 3 end))
finish()
git('add', '.')
git('commit', '-qm', 'change')
entry.files[1].xy = nil
current = nil
update()
assert(vim.wait(60000, function() return current and not status end), tostring(status))
assert(calls == 3)
local facts
require('scm.dcp').facts(entry, function(raw) facts = raw end)
assert(vim.wait(60000, function() return facts ~= nil end))
assert(facts.head['value.lua'][1].why.gist == 'Return the new value')
print('OK automatic Story')
