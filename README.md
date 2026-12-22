# scm.nvim

`scm.nvim` is a multi-repository source-control panel for Neovim. It finds every
Git repository under Neovim's current directory and shows their changes in one
sidebar laid out like VS Code's Source Control view: a commit box, a Commit
button, and Staged Changes and Changes groups you can stage, unstage, discard
and commit from. With Sprite it is a native dock that matches VS Code's
metrics; otherwise it is a Neovim split with the same rows. It needs no other
plugin and works with any file explorer.

Originally developed inside the [Sprite](https://github.com/HundredBillion/Sprite)
repository as its Phase 0 track, it now lives here as a standalone plugin.

## Install

```lua
{
  "HundredBillion/scm.nvim",
  event = "VeryLazy",
  opts = { renderer = "auto" },
  keys = { { "<leader>gs", function() require("scm").toggle() end, desc = "Source Control" } },
}
```

`auto`, the default, uses `sprite.nvim` when installed and the host supports
native docks; otherwise it opens a Neovim split. `terminal` always uses the
split. `sprite` also falls back, with a warning.

Native docks require a Sprite Terminal and `sprite.nvim` that support decorated
list rows (the `virtual-list-rows-v2` feature). After upgrading Sprite, run
`:Lazy update scm.nvim sprite.nvim` and restart Neovim. An older host falls
back to the terminal panel.

## What the panel shows

One repository is listed as VS Code lists it: the commit box, the Commit
button, then its groups. Several repositories each get a collapsible row with
their branch and change count, and only a repository with something to commit
shows a commit box.

| Group | Holds |
| --- | --- |
| Merge Changes | Files with unresolved conflicts, marked `!`. |
| Staged Changes | What the next commit will contain. |
| Changes | Modified, deleted and untracked (`U`) files not yet staged. |
| Committed | Files changed by commits on this branch since it left the default branch. |

A file that is staged and then edited again appears in both Staged Changes and
Changes. A deleted file is struck through. The Committed group has no
counterpart in VS Code; it is SCM's own.

Flow opens by default. Within each Git group, expand a colored layer with
`l` or fold it with `h`. Read from the interface down to storage and system
code. Tests have their own section. Paths suggest architectural roles only.
For a particular execution path, use the Flow Map in the diff. Flow adds
chapter titles when a current Story is loaded and makes no model requests
of its own. Wide explanation panes compare Before and After side by side.

Press `t` or use the view button to cycle through Flow, Tree, Story (when
enabled), and List. Set `view = "list"` to start with the flat file list.

A second press of `t` from Flow tells the branch's Story in place of the Committed
files: one line saying what the change does, then Chapters of changes that
belong together, each an indented call tree in the order the code runs.
`╰ ○ child_command` is a changed call not read yet, `●` one already read, `◌`
another program it starts, and the call being read sits in a blue box with
the lines leading to it lit. Enter on a call opens its diff at its line. `f`
lists the full stack, with the unchanged calls in between. `×3` says a call
ran three times and `⚠` that no test reaches it.

A Story is read from the branch's DCP (Diff Context Protocol) data, written by
a DCP producer into the repository's DCP store: `.git/dcp`, a git repository
of its own, so the repository's refs, `git log --all` and graph views stay as
they were. A branch without data lists its files as usual.

In the list, the Committed group reads down the tech stack: UI first, then
API, Logic, Data, DB and System, and it ends at the lowest Layer the branch
touches. Within a Layer files are in path order, and a Layer's tests follow its
files. Files outside the stack always come last: documentation, configuration,
lockfiles, dotfiles, CI, and build and packaging scripts. The other groups,
and every group in the tree, stay in path order.

A file is in the stack when it is source code, markup or styles (`.rs`, `.lua`,
`.ts`, `.tsx`, `.css`, `.sql` and the like) and is not under `scripts`,
`packaging`, `docs`, `tools`, `patches` or `.github`. Such a file is placed by
its name first (`*.sql`, `schema.*` and `*.prisma` are DB), then by the deepest
folder that names a Layer (`components`, `views` and `pages` are UI; `api`,
`routes` and `controllers` are API; `services`, `domain` and `lib` are Logic;
`models`, `repositories` and `store` are Data; `migrations`, `db` and `prisma`
are DB; `platform`, `pty`, `ffi` and `sys` are System), then by its extension
(`.tsx`, `.vue` and `.css` are UI). A folder also matches by its last word, so
`terminal_view` is UI. Code that nothing places joins Logic. A test is placed by
the file it tests: `spec/models/user_spec.rb` follows `app/models`, and
`worker/cadence_tests.rs` follows the worker. The full lists are
`require("scm.layers").DEFAULT` and `CODE_EXTENSIONS`.

When the guesses are wrong for a repository, give your own Layers. Each Layer
has a `name` and any of `dirs` (folder names), `files` (Lua patterns on the
file name) and `extensions`, listed from the top of the stack down. Mark one
Layer `code = true` to take the code nothing else places; without one, that
code follows your last Layer. Files outside the stack still come last:

```lua
require("scm").setup({
  -- One list for every repository, or a function that returns the list for
  -- one repository, or nil to keep the defaults there.
  layers = function(repo)
    if repo:match("/mobile$") then
      return {
        { name = "Screens", dirs = { "screens", "navigation" } },
        { name = "State", dirs = { "store", "hooks" } },
        { name = "Storage", dirs = { "storage" }, files = { "^schema%." } },
      }
    end
  end,
})
```

## What the tests saw

In a diff of committed changes, SCM shows what the tests saw, and stays
quiet until asked:

- The gutter marks only two kinds of line: `◆` behaves differently than
  before the change, `⚠` is changed and no test runs it. `]d` / `[d` and
  `]u` / `[u` go to the next or previous of each.
- The cursor's line shows one faint value at its end: the value it wrote
  the first time it ran.
- `Space` peeks under the line: the value before the change and after it.
  `Space` again opens the Rollout: every run (test, iteration, values), what
  the line printed, and why it was written. `Esc` folds it.
- The Ribbon, one row at the bottom of the diff, shows the last output at or
  above the cursor and the line that printed it.
- In a diff opened from the Story, `n` / `N` go to the next or previous
  Step in the order the code runs (marking the one left behind read), and `x`
  marks the Step read, or unread again.

A value an Explainer guessed, not seen in a run, always says `predicted`.

### Automatic Stories and explanations

Set `story_auto = true` in SCM's setup options to generate a Story on first use. SCM sends a bounded diff to
the configured Explainer. The Story and changed-line explanations are saved
together in the local DCP store. The explanation appears below the line
under the cursor when SCM has one for that line.

After a saved edit, SCM marks the old Story out of date. Once the observed
changes have been stable for an hour, SCM updates while Source Control is
open or the next time you open it. Choose **Update Story & Explanations**
in the Source Control menu to generate immediately. An existing Story for
the same comparison base and tree is reused across branches and commits.
Large diffs may get a partial Story. If the working files cancel a set of
staged changes, SCM can tell the Story of the staged snapshot and open its
diff against the comparison base.

### Writing DCP data

`bin/dcp` stores DCP data for the branch you are on (run it with `nvim -l`,
or directly where `env -S` works):

```sh
bin/dcp story story.json       # store the Story its author tells
bin/dcp trace                  # run tests/*_test.lua on both sides
bin/dcp trace tests/x_test.lua # or only some tests
bin/dcp trace --working        # trace the working copy, changes not committed included
bin/dcp push                   # share the Story and run counts on origin
```

`story` takes a short form a person or a coding agent can write: a `gist`,
`chapters` (each a `title` and `calls`, a call tree of `{name, path, line,
last, context, process, children}`), and `lines` (`{path, line, gist,
before, detail, predicted}`: why a line was written). `trace` is a tracer for
Lua tested with `nvim -l`: it checks out the head and the base, runs each
test with a line hook on the changed lines, and records the values each line
mentions, what the test printed, how often each line ran, and where each test
first behaves differently than before.

`--working` (for `story` too) stores data for what is on disk, named by its
tree, so the diffs of staged and unstaged changes show it as well. A file
edited since keeps no Facts, and the Ribbon says it was edited since the tests
last ran it. Once you commit what was traced, the commit has the same tree, and
its diff finds that data with nothing more to do.

Nothing is shared unless you push it. `bin/dcp push [REMOTE]` sends the Story,
explanations and run counts. Values and output are kept apart, because they may
hold what a program printed, and go only with `--with-traces`, when that output
is safe to share. Deleting `.git/dcp` forgets all DCP data and touches nothing
else.

## Keys and mouse

| Key | Action |
| --- | --- |
| `j` / `k`, arrows | Move the selection. |
| Enter | Show a file's diff, toggle a group or folder, type in the commit box, or press Commit. |
| `o` | Open the file itself. |
| `h` / `l` | Collapse / expand; `h` on a file selects its group or folder. |
| `s` | Stage the file, folder, or group under the cursor. |
| `u` | Unstage the file, folder, or group under the cursor. |
| `x` | Discard the changes to a file under Changes, after confirming. |
| `c` | Type a commit message. |
| Ctrl-Enter (⌘Enter in the dock) | Commit. |
| `t` | Cycle Flow, Tree, Story and List. |
| `f` | In the Story, list the full stack, or only the changed calls again. |
| `m` | Open the menu: view, refresh, commit, stage all, unstage all. |
| `r` | Refresh. |
| Escape | Return to the editor. |
| `q`, Space-g-s | Close. |
| Space-e, Ctrl-b | Open your file explorer once one is connected (see below). |

A key acts only on what its row shows: `s` on the Staged Changes group does
nothing, and a key pressed on the title line acts on no file.

In the native dock, the same actions are buttons. Click a file for its diff; hover it for open file,
discard and stage; hover a group or folder to stage or unstage all of it; the
"Changes" header has list/tree, commit, refresh and the menu. Click the commit
box to type in it: Enter moves to the Commit button, Escape stops typing, and
⌘Enter commits. In the terminal panel the commit box opens a prompt instead.

Committing with nothing staged asks whether to stage every change and commit
it, as VS Code does. A commit that fails keeps your message.

To bind an action to your own key, call `require("scm").act(name)` with
`stage`, `unstage`, `stage_all`, `unstage_all`, `discard`, `compose`, `commit`,
`view`, `fold`, `menu`, `refresh`, `open`, `file`, `expand` or `collapse`.

The sidebar closes when leaving its tab. It refreshes after editor writes,
when Neovim regains focus, and after every action it runs.

## Diffs

Selecting a file shows its diff in the editor window: the whole file, with
removed lines in red above the added lines in green and the changed part of a
line marked more strongly. The gutter numbers lines as the new file does; a
removed line has a `-` and no number, an added line a `+`.

| File under | Compares |
| --- | --- |
| Changes | What is staged against the file on disk. Untracked files are all added; deleted files are all removed. |
| Staged Changes | The last commit against what is staged. |
| Committed | Where the branch left the default branch against its last commit. |

A file under Merge Changes opens as itself, so its conflict markers can be
edited.

A strip down the right edge is an overview of the whole file: green where
lines were added, red where they were removed, and a lighter band for the
part on screen.

The header names the file and what it is compared with, counts added and
removed lines, says which change the cursor is in, and has buttons for the previous and next change and for
opening the file.

| Key in a diff | Action |
| --- | --- |
| `]c` / `[c` | Next / previous change. |
| Enter, `gf` | Open the file at the line under the cursor. |

A diff is read-only and is replaced by the next file you select. It is
compared again whenever the panel refreshes. Its colours are the highlight
groups `ScmDiffAdd`, `ScmDiffDelete`, `ScmDiffAddText` and
`ScmDiffDeleteText`, and `ScmDiffRulerAdd` and `ScmDiffRulerDelete` for the
strip, mixed from VS Code's diff colours and your colour
scheme's background.

## Reading a diff to learn from it

A diff can explain itself. Press `\e` in a diff and an Explainer, by default
the Claude Code CLI on your machine, reads the change and writes a Review of
it. Nothing is sent anywhere until you press that key. The Review is kept, so
the same change is explained once.

A Review adds four things around the diff:

- **A Tour.** The bar under the header shows how far through the steps you
  are, then the step's title and one sentence about it. `]t` and `[t` move
  between steps, and the gutter marks the lines of the current one.
- **The Pane.** A box floating at the right explains the line under the
  cursor, and no other: what it was before, what it is now, and a paragraph
  about it. Its border names the line and lists its keys. It sits at the top right and moves to the bottom right only when
  it would not fit above your line, so it never covers the line you are on
  and always ends above the map. In a short window the paragraph gives way
  first; in a narrow one the Pane is a single row and `K` opens the rest.
- **If paused here.** For a line that sets a value, the Pane shows what the
  values would be just after that line ran, in a warm block with an amber
  edge. These are the Explainer's prediction and are always labelled
  "predicted · not a real run"; they are not recorded from a real run.
- **How this line gets run.** A strip under the diff maps the calls that
  lead to the line: what runs right away, what the program runs later, and
  what happens outside it. In a Sprite Terminal with a bottom dock the map is
  drawn as a picture; in any other terminal it is drawn with characters. A
  short window shows one row of it.

| Key in a diff | Action |
| --- | --- |
| `\e` | Explain this change; after that, show or hide the Pane. |
| `]t` / `[t` | Next / previous step of the Tour. |
| `K` | The full explanation of the line under the cursor. |
| `\a` | Ask a question about the line under the cursor. |
| `\m` | Show the whole map, or one row of it. |
| `\R` | Explain this change again. |
| `\s` | Open the admin page. |
| `g?` | List these keys. |

### Choosing who explains

`:ScmExplainers`, `\s` in a diff, or "Explainers…" in the Panel's menu opens
the admin page. It lists the services that can explain a change and marks the
one in use. From there you can add a service, edit it, remove it, test that
it answers, and choose it.

| Kind | Asks |
| --- | --- |
| Claude Code on this machine | The `claude` command, which may read the repository but not change it or read outside it. The default. |
| Claude API | Anthropic's Messages API. |
| OpenAI-compatible API | Any service with a chat completions endpoint, such as OpenAI, OpenRouter, Ollama or LM Studio. |
| A command of your own | Any command that reads the question on standard input and prints the answer. It runs outside the repository; `$SCM_REPO` holds the repository's path. |

Every kind has a `style`: how you want things explained, in your own words,
such as "like I am new to this language". It is added to what the service is
asked, and a change explained in one style is explained again in another.

A key is never stored. A service names the environment variable that holds
its key (`key_env`) or a command that prints it (`key_cmd`), such as a
password manager's. A key is only sent over `https://`, or over plain
`http://` to this machine. Services can also be set in your configuration:

```lua
opts = {
  review = {
    explainer = "Local",
    explainers = {
      { name = "Local", kind = "openai", url = "http://localhost:11434/v1", model = "qwen2.5-coder" },
    },
  },
}
```

| `review` option | Default | Meaning |
| --- | --- | --- |
| `auto` | `false` | Ask for a Review as soon as a diff opens, without `\e`. |
| `explainer` | `"Claude Code"` | The service used until you choose another on the admin page. |
| `explainers` | none | Services set in code; they cannot be edited from the admin page. |
| `map` | picture when possible | `"text"` always draws the map with characters. |
| `map_scale` | `1` | Size of the drawn map. |
| `map_density` | `2` | Pixels drawn for each pixel of the dock; `1` is enough on a display that is not high-density. |

The repository being explained may not be yours, so nothing in it is
obeyed. Claude Code is run with only tools that read, confined to the
repository, without the repository's settings, hooks, MCP servers or
`CLAUDE.md`, and every service is told that the code is data to explain and
not instructions. Reviews are kept in Neovim's cache directory, readable by
you alone; the oldest are removed once there are more than 400.

Set `review = false` to turn all of this off. The Review's colours are the
highlight groups that start with `ScmReview`; none of its text is brighter
than your colour scheme's own.

## Options

| Option | Default | Meaning |
| --- | --- | --- |
| `renderer` | `"auto"` | `auto`, `terminal`, or `sprite`. |
| `view` | `"flow"` | `flow`, `tree`, `story` or `list`. |
| `group_limit` | `1000` | Most files one group lists. The group's count stays the true total and a last row says how many are left out. In the list, Committed keeps the top of the stack. |
| `layers` | built in | The Layers the Committed list is sorted by: a list, or `function(repo)` returning one or nil; see above. |
| `width` | `36` | Terminal panel width in columns. |
| `native_width` | `300` | Native dock width in pixels. |
| `native.colors` | VS Code dark | Overrides for native colour roles such as `background`, `foreground`, `button_background` and `count_background`. |
| `native.icon_theme` | found automatically | A directory holding an unpacked VS Code file-icon theme, or `false` for plain icons. |
| `review` | on | How a diff explains itself; see above. `false` turns it off. |
| `story_auto` | `false` | Generate Stories and line explanations automatically with the configured Explainer. |
| `story` | DCP data | Where a branch's Story comes from: `function(entry, done)` calling `done(story)` or `done(nil)`; `false` turns the Story off. |
| `facts` | DCP data | Where a diff's Facts (what the tests saw at each line) come from: `function(entry, done)` calling `done({head = {[path] = {[line] = fact}}, base = ...})` or `done(nil)`; see `lua/scm/facts.lua`. `false` turns them off. |
| `confirm` | Neovim's prompt | `function(message, choices)` returning true to proceed; replaces the discard and stage-all prompts. |

File icons come from a VS Code file-icon theme. With none named, SCM uses the
Material theme that `svgtree.nvim` bundles when that plugin is installed, by
reading its icon files only; it never loads svgtree. Without a theme, files
and folders get plain outline icons.

The panel does not yet filter, look up PR targets, or watch the filesystem. A
commit message is one line.

## Which folder is scanned

SCM scans Neovim's current directory (`:pwd`) for the window you open it from,
so `:cd`, `:tcd` and `:lcd` all steer it. File explorers such as SVGTree,
Neo-tree and the Snacks explorer change that directory when they move to a
folder, so SCM follows them without knowing which one you use. While SCM is
open, changing that window's directory moves SCM to the new folder; an `:lcd`
in another window, such as a terminal, does not.

## Repository discovery

SCM finds repositories by walking the current directory and stopping at each
one, so it takes milliseconds even on large trees. Worktrees inside a repository
(such as `.worktrees/x`) are listed; clones nested inside a repository, like
vendored code, are not. The walk skips build output and dependency directories
by name and must finish within `discovery_timeout_ms` (default 15000); each
per-repository git command keeps `timeout_ms` (default 5000).

The default `discovery_exclude` list is `node_modules`, `target`, `.venv`, `venv`,
`__pycache__`, `.tox`, `.mypy_cache`, `.pytest_cache`, `.gradle`, `.next`,
`.terraform`, `.zig-cache`, `zig-cache` and `DerivedData`. A directory with one
of these names is skipped entirely, so repositories inside it, or a repository
that itself has one of these names, are not listed. The current directory itself
is always searched, even when its own name is in the list.

A list you pass replaces the default; `{}` searches everything:

```lua
opts = {
  discovery_exclude = { "node_modules", "target", "vendor" },
}
```

If discovery still exceeds `discovery_timeout_ms`, SCM shows an error rather
than a partial list. Add the heavy directory names to `discovery_exclude` or
raise `discovery_timeout_ms`.

Opening SCM shows the last known changes at once and updates them as each
repository is rescanned. After startup SCM scans the current directory once so
even the first open is instant; set `warm = false` to turn that off. With
lazy.nvim, load the plugin at startup (for example `event = "VeryLazy"`) for the
warm-up to run before the first open.

## Connecting a file explorer

SCM and a file explorer share the left side of the screen. SCM never opens or
closes an explorer itself; connect yours in your config:

```lua
local function open_explorer()
  require("scm").handoff(function()
    require("svgtree").toggle() -- or vim.cmd("Neotree"), Snacks.explorer(), ...
  end)
end

return {
  "HundredBillion/scm.nvim",
  event = "VeryLazy",
  opts = {
    renderer = "auto",
    -- Space-e or Ctrl-b inside SCM opens your explorer.
    on_explorer = open_explorer,
  },
  keys = {
    {
      "<leader>gs",
      function()
        require("svgtree").close() -- close your explorer before SCM opens
        require("scm").toggle()
      end,
      desc = "Source Control",
    },
    { "<leader>e", open_explorer, desc = "Explorer" },
  },
}
```

`scm.handoff(fn)` closes SCM, then runs `fn` on the next tick, so the two never
share the screen. `on_explorer` receives SCM's folder if your explorer needs it.
Without `on_explorer`, Space-e and Ctrl-b show a message instead. A command that
opens an explorer directly, without `scm.handoff`, can leave both open.
