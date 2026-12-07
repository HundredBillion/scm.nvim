vim.env.XDG_STATE_HOME = vim.fn.tempname()
vim.opt.runtimepath:prepend(vim.uv.cwd())
local Store = require('dcp.store')
local root = vim.fn.tempname()
vim.fn.mkdir(root, 'p')
local function git(...)
  local out, err = Store.git(root, {...})
  assert(out, err)
  return out
end
local function write(name,content) vim.fn.writefile({content},root..'/'..name) end
git('init','-q','-b','main'); git('config','user.name','Test'); git('config','user.email','test@example.com')
write('x.lua','base'); write('y.lua','base'); git('add','.'); git('commit','-qm','base')
local base=git('rev-parse','HEAD')
local Story=require('dcp.story')
local Dcp=require('scm.dcp')
local entry={path=root,comparison_base=base,view='story',files={{path='x.lua'}}}
local function form(label, name)
  return {gist=label,chapters={{title=label,calls={{name=label,path=name,line=1}}}},lines={{path=name,line=1,gist=label}}}
end
write('x.lua','change x')
local a=Store.change(root,{base=base,working=true})
a.snapshot_tree=a.tree
Story.store_snapshot(root,form('Exact X explanation','x.lua'),a)
vim.uv.sleep(1100)
write('y.lua','change y')
local b=Store.change(root,{base=base,working=true})
Story.store_snapshot(root,form('Newer Y explanation','y.lua'),b)
write('y.lua','base')
Dcp.set_snapshot(entry, a)
local story, facts
Dcp.story(vim.tbl_extend('force', entry, {snapshot=a}),function(v) story=v or false end)
Dcp.facts(entry,function(v) facts=v or false end)
assert(vim.wait(5000,function() return story ~= nil and facts ~= nil end))
assert(story.gist == 'Exact X explanation')
assert(facts.head['x.lua'] and facts.head['x.lua'][1].why.gist == 'Exact X explanation', 'undo reuses the exact explanation')
git('add','.'); git('commit','-qm','Tree X')
local latest=git('rev-parse','HEAD')
Story.store(root,form('Committed X explanation','x.lua'),{base=base,head=latest})
Store.store(root,{'update-ref','-d',a.ref})
vim.uv.sleep(1100)
git('commit','--allow-empty','-qm','No content change')
entry.snapshot, entry.view = nil, 'committed'
local at=Store.change(root,{base=base})
at.snapshot_tree=git('rev-parse','HEAD^{tree}')
entry.snapshot=at
Store.write(root,at.ref,{['counts.json']='{}'},at)
story, facts = nil, nil
Dcp.story(entry,function(v) story=v or false end)
Dcp.facts(entry,function(v) facts=v or false end)
assert(vim.wait(5000,function() return story ~= nil and facts ~= nil end))
assert(story and story.gist == 'Committed X explanation', 'an empty commit reuses the committed Story')
assert(facts.head['x.lua'] and facts.head['x.lua'][1].why.gist == 'Committed X explanation',
  'committed counts cannot hide the saved explanation')
local archived = vim.tbl_extend('force', at, {head=string.rep('f', #at.head)})
archived.ref = Store.refs(archived.head, base)
Story.store_snapshot(root, form('Archived X explanation', 'x.lua'), archived)
local old_ref = Store.refs(latest, base)
Store.store(root, {'update-ref', '-d', old_ref})
story = nil
Dcp.story(entry,function(v) story=v or false end)
assert(vim.wait(5000,function() return story ~= nil end))
assert(story and story.gist == 'Archived X explanation', 'the tree trailer survives loss of the source commit')
write('y.lua','worktree-only test edit')
local mismatch = Store.change(root,{base=base,working=true})
local anchors = Store.anchors()
local anchor = anchors:line(Store.blob(root, mismatch.tree, 'x.lua'), 1)
Store.write(root,mismatch.ref,{
  ['anchors.json']=Store.encode(anchors.spelled),
  ['counts.json']=Store.encode({lines={[anchor]=13}}),
},mismatch)
facts = nil
Dcp.facts(entry,function(v) facts=v or false end)
assert(vim.wait(5000,function() return facts ~= nil end))
assert(not facts.head['x.lua'][1].runs, 'committed Facts must not show results from a different working tree')
write('y.lua','base')
print('OK DCP snapshot reuse')

local staged_path = 'staged café.lua'
write(staged_path, 'staged only')
git('add', '--', staged_path)
assert(vim.uv.fs_unlink(root .. '/' .. staged_path))
local function worker(action, input)
  local result = vim.system({vim.v.progpath, '-l', 'bin/dcp-story-worker.lua', action},
    {stdin=vim.json.encode(input), text=true}):wait()
  assert(result.code == 0, result.stderr)
  return vim.json.decode(result.stdout)
end
local staged = worker('snapshot', entry)
assert(staged.index, 'use the staged tree when the working tree cancels its changes')
worker('save', {repo=root, at=staged, form=form('Staged explanation', staged_path)})
entry.snapshot, entry.view = staged, 'story_index'
story, facts = nil, nil
Dcp.story(entry,function(v) story=v or false end)
Dcp.facts(entry,function(v) facts=v or false end)
assert(vim.wait(5000,function() return story ~= nil and facts ~= nil end))
local step = story.chapters[1].steps[1]
assert(step.staged and step.path == staged_path)
assert(facts.head[staged_path][1].why.gist == 'Staged explanation')
print('OK staged snapshot and UTF-8 path')
