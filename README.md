# tab-workspace.nvim — one tab, one project

Make every tab a self-contained project view:

- **buffer isolation** — a buffer is listed only in the tab that shows it (bufferline gets one workspace per tab);
- **per-tab cwd** — every tab has its own root directory, and `.nvim.lua` applies only there;
- **reliable snapshots** — each tab's layout + buffers + cwd + auxiliary roots are saved per project and restored on demand;
- **workspaces** — a named group of projects (tabs); open the whole group with one keystroke.

No dependency on `resession.nvim`: the session core is built in (about 600 lines,
`store.lua` + `snapshot.lua` + `registry.lua`), so saving is per-project and can
never overwrite another project's state.

## Requirements

- Neovim >= 0.10 (uses `vim.fs`, `vim.json`, `vim.uv`)
- Optional: [neo-tree.nvim](https://github.com/nvim-neo-tree/neo-tree.nvim) (multi-root tree), `overseer.nvim` / `nvim-dap` (`.nvim.lua` `w.task` / `w.launch`)

## Installation

With lazy.nvim:

```lua
{
  dir = "~/neovim-plugins/tab-workspace.nvim",
  event = "VeryLazy",
  config = function()
    require("tab_workspace").setup({
      auto_root = true,
      root_markers = { ".git", "Cargo.toml", "package.json", "pyproject.toml" },
    })
  end,
}
```

Nothing is `require`d at startup that needs an optional plugin: neo-tree is
loaded on demand, and overseer / dap are only touched by `.nvim.lua`.

## Model

| Concept | What it is |
| --- | --- |
| **project** | one tab + one main root (`:tcd`), plus optional auxiliary roots |
| **workspace** | a named, ordered group of projects — “open the frontend+backend pair” |
| **snapshot** | the persisted state of one project: layout tree, buffer list, cwd, aux roots |

Rules:

- Opening a workspace opens/focuses one tab per project and focuses the last active one.
- Closing a tab only closes the view; the workspace definition (and its snapshot) stays. Removing a project from a workspace is an explicit action.
- A tab with a root you have never saved becomes a single-project workspace named after the root, lazily.
- The same root may exist in several workspaces, but not twice inside one.

Data on disk (`stdpath("data")/tab_workspace/`):

```
workspaces.json          -- { v = 1, workspaces = { { id, name, mru, active, projects = { { id, root, name } } } } }
state/<project-id>.json  -- snapshot: { v = 3, root, aux, wins, bufs, mtime }
imported.json            -- bookkeeping for the one-time legacy import
```

Writes are atomic (`.tmp` + rename); a corrupt snapshot loses only that tab's
layout, never the workspace definition.

## Public API

```lua
local ws = require("tab_workspace")

ws.setup(opts?)            -- see Configuration

-- workspaces
ws.picker(opts?)                    -- unified picker: open tabs + workspaces (+ add/new)
ws.open_workspace(name_or_id)       -- open (or focus) a whole workspace
ws.new_workspace(dir?)              -- create a workspace from a directory
ws.add_project(dir?)                -- add a project to the current tab's workspace
ws.close_project()                  -- close the current tab (definition kept)
ws.close_workspace()                -- close all tabs of the current workspace
ws.delete_workspace(name?)          -- delete a saved workspace (definitions + snapshots)
ws.rename_workspace()
ws.workspaces()                     -- saved workspaces, MRU order
ws.current_workspace()              -- workspace of the current tab

-- tabs / projects
ws.tab_items(opts?)                 -- MRU-sorted list of open tabs
ws.goto_tab(target)                 -- tabpage handle | index | tab_items() item
ws.alternate()                      -- jump to the previous tab
ws.set_workspace_name(name)         -- rename the current workspace / root alias

-- roots
ws.root()                           -- current tab root
ws.set_root(dir)  ws.prompt_root()  ws.root_back()  ws.root_unpin()
ws.attach_root(dir)  ws.detach_root(dir)  ws.aux_roots()

-- persistence
ws.save_session(opts?)              -- write every tab's snapshot now (autosave otherwise)
ws.edit_local_settings()  ws.reload_local_settings()
```

`session`, `snapshot`, `store`, `registry`, `roots` and `local_settings` are
implementation detail; `ws.load_session()` / `ws.delete_session()` /
`ws.attach_resession()` remain as compatibility aliases.

## Keymaps and commands

Only the entry point gets a key — everything else is an action inside it:

```lua
vim.keymap.set("n", "<leader>lwl", ws.picker, { desc = "Workspace list" })
vim.keymap.set("n", "<leader>lwq", ws.close_workspace, { desc = "Close workspace" })
vim.keymap.set("n", "<leader>lw+", ws.attach_root, { desc = "Attach extra root" })
vim.keymap.set("n", "<leader>lw-", ws.detach_root, { desc = "Detach extra root" })
vim.keymap.set("n", "<leader>lwp", ws.toggle_root_pin, { desc = "Pin / unpin root" })
```

| Key | Action |
| --- | --- |
| `<leader>lwl` | unified list: open tabs, saved workspaces, “add project”, “open new workspace” |
| `<leader>lwq` | close the current workspace's tabs (definition kept) |
| `<leader>lw+` / `<leader>lw-` | attach / detach an auxiliary root to this project |
| `<leader>lwp` | pin the root to the current cwd / unpin and go back to auto-follow |

Picking a saved workspace opens its action menu (`open/switch`, `add project`,
`rename`, `edit local config`, `close tabs`, `delete`); picking a tab or the two
`+` entries act immediately. The same actions are available as commands:

`:TabWorkspace picker|save|new|add|close|close-project|delete|rename|edit|reload|attach|detach|pin|tree`

The picker's `select` can be injected to reuse the host's UI:

```lua
ws.picker({ select = require("ui.picker").select })
```

## The tree (`integrations/neo_tree.lua`, optional)

An external neo-tree source named `workspace` that shows the current tab's
main root plus its auxiliary roots. State is per `(source, tabid)`, so each tab
gets its own tree without configuration. Groups (workspaces) are invisible to
the tree by design — opening a file from another project must not happen in the
current tab.

## Terminal windows (`integrations/tab_terminal.lua`, optional)

A terminal process cannot be serialized, so a snapshot records only the *kind*
of terminal window — `panel`, `sidebar`, or a plain split holding a terminal —
plus its position, size and cursor. On restore, if
[tab-terminal.nvim](https://github.com/huayue5201/tab-terminal.nvim) is
installed, `restore_win` starts a fresh shell in that window with the tab's cwd.
Without it the window stays empty, but the rest of the layout is still restored
(unlike before, when a terminal window made resession discard the whole tab).

Terminal buffers never enter `bufs` and never get `buflisted`.

## Autosave

There is no manual "save session" step; snapshots are written:

- on a timer (default 60s),
- on `VimLeavePre`,
- on `TabLeave` (so the tab you just left is current when it is captured),
- and on every structural action (`open_workspace`, `add_project`, …).

```lua
require("tab_workspace.session_guard").setup_autosave({ interval = 60 })
```

A tab-scoped save can never clobber another project: snapshots are keyed by
project id, not by a global “current session”.

## Multi-root (main root + auxiliary roots)

`attach_root()` adds a sibling directory to the current project (e.g. a shared
library, a docs checkout). Auxiliary roots:

- appear next to the main root in the `workspace` tree source;
- are searched by `find_root()` for file→root resolution;
- are saved in the project's snapshot (and restored with it);
- do **not** affect cwd or `.nvim.lua`, which follow the main root only.

## Configuration

```lua
require("tab_workspace").setup({
  auto_root = true,             -- follow the file being opened to its project root
  root_markers = { ".git", ... },
  takeover_exrc = false,        -- treat .exrc like .nvim.lua
  guard_cwd = true,             -- recover from a deleted cwd
  lsp_stop_on_leave = true,
  lsp_restart_on_enter = true,
  lsp_stop_delay = 5000,
  store = {                     -- session core
    dir = "tab_workspace",      -- relative to stdpath("data"), or an absolute path
    legacy_dir = "session",     -- old resession dir, imported once
  },
})
```

### Migration from resession

On the first `setup()` the plugin imports `<data>/session/*.json` (the old
`<leader>lss` files) into one workspace per file and a matching project
snapshot; the original files are left untouched and the import is idempotent
(`imported.json`). Host config can then drop
`require("resession").setup(...)`, `store.setup()`, `attach_resession()` and the
`resession.extensions.tab_workspace` extension.

## Tests

```sh
bash tests/run.sh
# or individually:
nvim --headless -u NONE -l tests/tab_workspace_session.lua      # no cross-tab leaks, no extra tab, groups
nvim --headless -u NONE -l tests/tab_workspace_multiroots_ux.lua # multi-root user flows (tree/snapshot/tab)
```

Every test points `store.dir` at a temp directory, so the real
`stdpath("data")` is never touched.

## Design notes

- **Why one tab per project**: the tab *is* the workspace (like a tmux window per repo). Splits are windows inside it; “group” is metadata above it, which keeps buffer ownership, LSP lifetime and close semantics unambiguous.
- **Why not `:mksession`**: `sessionoptions` is global, buffer selection can't be filtered, and `:mksession` strips the `cd` lines this plugin needs for per-tab roots.
