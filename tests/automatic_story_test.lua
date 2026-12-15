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
vim.fn.writefile({'return 22'}, root .. '/value.lua')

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
vim.fn.writefile({'return 333'}, root .. '/value.lua')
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
vim.fn.writefile({'return 4444'}, root .. '/value.lua')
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

-- A branch switch can leave the base and changed tree exactly as they were.
vim.fn.writefile({'return 55555'}, root .. '/value.lua')
entry.files[1].xy, entry.branch = ' M', 'main'
update(true)
assert(vim.wait(5000, function() return calls == 4 end))
git('switch', '-qc', 'same-tree')
entry.branch = 'same-tree'
status = nil
update()
assert(vim.wait(5000, function() return status == 'Updating Story…' end), tostring(status))
assert(calls == 4)
git('add', '.')
git('commit', '-qm', 'commit the in-flight Story tree')
entry.files[1].xy = nil
status = nil
update()
assert(vim.wait(5000, function() return status == 'Updating Story…' end), tostring(status))
finish()
assert(not current.chapters[1].steps[1].working, 'saved Story uses the newest same-tree side')

-- Restart with a different HEAD and no old Story from the normal fallback.
vim.fn.writefile({'return 666666'}, root .. '/value.lua')
git('add', '.')
git('commit', '-qm', 'different tree')
local Dcp = require('scm.dcp')
local read_story = Dcp.story
Dcp.story = function(selected, done)
  if selected.snapshot then read_story(selected, done) else done(nil) end
end
local restarted = require('scm.automatic_story').new({now=function() return clock end})
local wait_seconds, previous_story
restarted:update(entry, false, function(story, message, remaining)
  previous_story, status, wait_seconds = story, message, remaining
end)
assert(vim.wait(5000, function() return wait_seconds or calls > 4 end), tostring(status))
assert(previous_story and status == 'Out of date' and wait_seconds == 3600 and calls == 4)
Dcp.story = read_story

-- Closing after snapshot starts cancels the request before an Explainer call.
local canceled = false
restarted:update(entry, true, function(_, message)
  if message == 'Preparing Story…' or message == 'Updating Story…' then
    restarted:cancel(root)
    canceled = true
  end
end)
assert(vim.wait(5000, function() return canceled end), tostring(status))
assert(not vim.wait(250, function() return calls > 4 end))
-- Two independent controllers share the lock and reuse the winner's saved result.
local first, second_done
restarted:update(entry, true, function(story, message) first = story and not message end)
assert(vim.wait(5000, function() return calls == 5 end))
local second = require('scm.automatic_story').new({now=function() return clock end})
local waiting
second:update(entry, true, function(story, message)
  waiting = message == 'Updating Story…'
  second_done = story and not message
end)
assert(vim.wait(5000, function() return waiting or calls > 5 end))
assert(waiting and calls == 5)
reply(nil, [[{"gist":"Reuse this Story","chapters":[{"title":"Return","calls":[{"name":"return","path":"value.lua","line":1}]}]}]])
assert(vim.wait(5000, function() return first and second_done end))
assert(calls == 5)
-- Undoing a branch back to its comparison base leaves no diff to generate.
vim.fn.writefile({'return 1'}, root .. '/value.lua')
local empty
second:update(entry, true, function(story, message) empty = not story and not message end)
assert(vim.wait(5000, function() return empty end))
local reads = 0
Dcp.story = function(...)
  reads = reads + 1
  read_story(...)
end
empty = nil
second:update(entry, false, function(story, message) empty = not story and not message end)
assert(vim.wait(5000, function() return empty end))
assert(reads == 0 and calls == 5, 'an already inspected empty diff stays quiet')
Dcp.story = read_story
second:cancel(root)
assert(not Dcp.set_snapshot(entry, nil), 'closing the controller already clears its cached snapshot')

git('restore', '--', 'value.lua')
git('switch', '-qc', 'distinct-tree', base)
vim.fn.writefile({'return 7777777'}, root .. '/value.lua')
entry.branch, entry.files[1].xy = 'distinct-tree', ' M'
local inherited
restarted:update(entry, false, function(story, message, remaining)
  if story or remaining then inherited = true end
end)
assert(vim.wait(5000, function() return inherited or calls > 5 end))
assert(not inherited and calls == 6, 'a new branch does not inherit an unrelated Story or cooldown')
restarted:cancel(root)
print('OK automatic Story lifecycle')

local Workspace = require('scm.workspace')
local Core, Scope = require('scm.core'), require('scm.scope')
local a, b = {path=root .. '/a', branch='main'}, {path=root .. '/b', branch='main'}
local panel_entries, refreshes = {a, b}, {}
local closed
Scope.current = function() return root end
Core.cached = function() return panel_entries end
Core.refresh = function(_, _, done, request)
  refreshes[#refreshes + 1] = request
  done(panel_entries)
end
package.loaded['scm.views.terminal'] = {
  open=function(_, _, on_closed)
    closed = on_closed
    return {render=function() end, close=function() end}
  end,
}
local story_calls, cancels = {}, {}
local controller = {
  update=function(_, repo, _, done)
    story_calls[repo.path] = (story_calls[repo.path] or 0) + 1
    if repo == a and story_calls[repo.path] <= 2 then done(nil, 'Out of date', 0.05) else done(nil) end
  end,
  cancel=function(_, path) cancels[path] = true end,
}
Workspace.setup({renderer='terminal', warm=false, story=function() end, story_auto=true, story_controller=controller})
Workspace.toggle()
panel_entries = {b}
Workspace.act('refresh')
assert(cancels[a.path])
assert(not vim.wait(100, function() return #refreshes > 2 end), 'removed repository left a live Story deadline')
panel_entries = {a, b}
Workspace.act('refresh')
assert(vim.wait(5000, function() return #refreshes == 4 end))
assert(refreshes[4].paths[a.path] and not refreshes[4].paths[b.path], 'only the expired repository is rescanned')
assert(story_calls[a.path] == 3 and story_calls[b.path] == 1)
closed()
assert(cancels[b.path])
print('OK Story refresh deadlines')
