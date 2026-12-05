# PR Viewer for Tern

A minimal pull request viewer for [Tern](https://stencil.so/tern). One keystroke opens the pull request of the branch you are on in a pane on the right, and it follows your terminal as you switch branches and worktrees. No dashboards, no tabs: just the checks, the description, the conversation and the review threads, with replies and resolve in place.

![PR Viewer beside a terminal](docs/screenshot.png)

## What it shows

- **Header**: title, state, merge state (ready, blocked, conflicts, behind), author, branches and `+/−` lines.
- **Summary**: checks passed, threads resolved and the review decision, like GitHub's merge box.
- **Description** of the pull request, rendered as Markdown.
- **Reviewers**: requested reviewers and each review's state.
- **Checks** of the last commit, failing first; click one to open its run. Folded when all pass.
- **Conversation**: comments and reviews, with author, bot and review badges and reactions.
- **Open threads** with the commented lines of the diff; **Resolved threads** folded underneath.

From the pane you can reply to a thread, resolve or reopen it, comment on the pull request and open any thread on GitHub.

## Install

Needs the [GitHub CLI](https://cli.github.com) signed in (`gh auth login`) on the machine that runs your panes.

```sh
tern plugin install github.com/davidlcarrascal/tern-pr-viewer
```

## Use

In a terminal inside a repository, press **⌥⇧⌘P** or run **Open PR viewer** from the palette. The viewer opens on the right and follows that terminal: a `cd`, `wt switch`, `git switch` or `gh pr checkout` there loads the new branch's pull request. Pressing the shortcut from another terminal of the tab moves the viewer to that one.

| Key | Action |
| --- | --- |
| `r` | Refresh (it also refreshes every minute) |
| `c` | Comment on the pull request |
| Enter / Shift+Enter / Esc | Send / new line / cancel while writing |

When the folder is not a repository, the branch has no pull request or the worktree was removed, the pane says so instead of showing an error.

## Develop

```sh
git clone https://github.com/davidlcarrascal/tern-pr-viewer
tern plugin link tern-pr-viewer
tern plugin types tern-pr-viewer   # tern.d.luau for luau-lsp
```

Tern reloads the plugin on every save.

## License

MIT
