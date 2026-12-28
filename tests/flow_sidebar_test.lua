vim.opt.runtimepath:prepend(vim.uv.cwd())
local model = require('scm.model')
local repo = {path='/example', files={}}
for _, path in ipairs({'db/a.sql','systems.json','systems.controller.js','hooks/useSystems.ts','Page.tsx','Page.test.tsx'}) do
  table.insert(repo.files,{path=path,xy='MM'})
end
local ui = {mode='flow'}
local rows = model.rows({repo},ui)
local names, files = {}, 0
for _,row in ipairs(rows) do
  if row.kind=='layer' then table.insert(names,row.label) end
  if row.kind=='file' then files=files+1; assert(row.badge and row.actions) end
end
local order='Interface,Client,API,Configuration,Database,Tests'
assert(table.concat(names,',')==order..','..order,vim.inspect(names))
assert(files==12)
local assets = {}
local native = require('scm.views.sprite').rows({},rows,ui,assets)
for i,row in ipairs(rows) do
  if row.kind=='layer' then
    assert(native[i].badge.color and assets[native[i].leading] and assets[native[i].icon])
    ui.collapsed = {[row.id]=true}
    local folded = model.rows({repo},ui)
    assert(#folded==#rows-1)
  end
end
local pane = require('scm.review.pane')
local note = {line={kind='+'}, before='["report-delivery"]', now='["personnel-data-client"]'}
local wide = pane.rows(note,80,10)
assert(wide[2][1][1]=='Before' and wide[2][3][1]=='After')
assert(pane.rows(note,36,10)[2][1][1]:find('was'))
ui.collapsed = {}
ui.stories = {['/example']={chapters={{title='Show roles',steps={{path='Page.tsx'}}}}}}
local function description()
  for _,row in ipairs(model.rows({repo},ui)) do
    if row.path=='Page.tsx' then return row.description end
  end
end
assert(description()=='Show roles')
ui.story_status = {['/example']='Out of date'}
assert(description()~='Show roles')
