-- Architectural reading order inferred from paths. Never imply a runtime call.
local layers = require('scm.layers')
local M = {}
local default = vim.deepcopy(layers.DEFAULT)
default[1].name = 'Interface'
default[2].files = {'%.controller%.','%.routes%.','%.handler%.'}
default[5].name = 'Database'
table.insert(default, 2, {name='Client', dirs={'hooks','client','clients'}})
table.insert(default, 6, {name='Configuration', extensions={'json','yaml','yml','toml'}})

M.colors = {'#be99ff','#79baff','#5de6c0','#83d7ff','#f3a7ea','#ffbf74','#ff918e','#ed9c70','#a5acc3'}
local symbols = {'Interface','Client','API','Logic','Data','Configuration','Database','System'}
local function tone(name)
  for i, label in ipairs(symbols) do
    if name == label then return i end
  end
  return 9
end

function M.rows(add, entry, group, members, depth, ui, file_row)
  local stack = layers.resolve(ui.layers, entry.path)
  if stack == layers.DEFAULT then stack = default end
  local titles = {}
  local story = (ui.stories or {})[entry.path]
  if story and not (ui.story_status or {})[entry.path] then
    for _, chapter in ipairs(story.chapters) do
      for _, step in ipairs(chapter.steps) do
        if step.path and not titles[step.path] then titles[step.path] = chapter.title end
      end
    end
  end
  local buckets = {}
  for _, file in ipairs(members) do
    local rank, test = layers.place(file.path, stack)
    if stack == default and file.path:match('[^/]+$'):match('^use%u[%w_]*%.[jt]sx?$') then rank = 2 end
    if test then rank = #stack + 3 end
    local bucket = buckets[rank] or {}
    buckets[rank] = bucket
    bucket[#bucket+1] = file
  end
  for rank = 1, #stack + 3 do
    local bucket = buckets[rank]
    if bucket then
      local name = (stack[rank] or {}).name or (rank == #stack+3 and 'Tests' or
        (rank == #stack+2 and 'Other files' or 'Code'))
      local id = 'layer:' .. entry.path .. ':' .. group .. ':' .. rank
      local open = not (ui.collapsed or {})[id]
      local color = tone(name)
      add({kind='layer', id=id, entry=entry, depth=depth, label=name, expanded=open,
        count=tostring(#bucket), tone=color})
      if open then
        for _, file in ipairs(bucket) do
          file.tone, file.title = color, titles[file.path]
          file_row(add, entry, group, file, depth+1, false)
        end
      end
    end
  end
end
return M
