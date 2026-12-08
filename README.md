# Git Workbench for Neovim

Git Workbench brings IntelliJ IDEA’s changelist-based Git workflow to Neovim. Group unfinished edits by task, select exactly what belongs in the next commit, and keep the remaining edits in their lists. You can assign separate lines of a single file to different lists and review the outgoing commits before pushing. [IntelliJ IDEA changelists](https://www.jetbrains.com/help/idea/managing-changelists.html) · [IntelliJ IDEA commit and push workflow](https://www.jetbrains.com/help/idea/commit-and-push-changes.html)

## Install

Use Neovim 0.11 or later and Git 2.41 or later. The plugin uses Neovim’s built-in UI and the Git executable on `PATH`. GitHub and GitLab review actions also use authenticated `gh` and `glab`, respectively.

For `lazy.nvim`, add this plugin spec.

```lua
{
  'FarahaniMehrshad/git-workbench.nvim',
  cmd = 'GitWorkbench',
  main = 'git_workbench',
  opts = {},
}
```

To develop from a local checkout, replace the repository name with `dir = '/path/to/git-workbench.nvim'`.

For a native Neovim package, clone the repository into any `pack/*/start` directory on your `packpath`. `setup()` is optional. Open a file in a Git repository and run `:GitWorkbench`. From an unnamed buffer, the command uses the current working directory.

## Changelists and commits

1. Press `n` to create a changelist. Highlight its heading and press `a` to make it active. Newly discovered tracked edits go to the active list. New untracked files appear under **Unversioned Files**.
2. Press `Enter` over a file to review its diff. In the diff, press `o` or `Enter` to jump to the selected line in the working file. Use `Space` to include or exclude the file, hunk, or line. Use a visual line selection to operate on several rows. Press `m` to move those edits to another list, or `A` in the panel to include the active changelist.
3. Press `c` to open the commit message or `C` to commit and open the push preview. Write the message and press `Ctrl-S`. In the message buffer, `g?` opens the message history and options for author, sign-off, signing, and Git hooks.
4. In the push preview, `Enter` shows a commit’s diff. Press `c` on a commit to push through it, `a` to restore the full outgoing range, or `p` to confirm the push. Use `t` to change the destination, `T` to choose tags, `u` to set upstream, or `U` to update from the destination after divergence.

| Key | Changes panel |
| --- | --- |
| `?` | Show all actions |
| `Enter` | Open the file diff or expand a group |
| `o` | Open the source file |
| `Ctrl-K` | Show the full file path |
| `Space` | Include or exclude a selection |
| `Delete` | Delete unversioned files after confirmation |
| `n` / `e` / `d` | Create, edit, or delete a changelist |
| `a` / `A` | Activate a changelist or select the active list for commit |
| `m` | Move selected edits to a changelist |
| `t` | Switch between changelists and staging |
| `s` / `u` | Stage or unstage paths |
| `c` / `C` / `p` | Commit, commit and push, or preview a push |
| `r` / `q` | Refresh or close the view |

Press `Delete` on an unversioned file, or select several file rows in Visual mode and press `Delete`. If you used `Space` to check files, press `Delete` on the **Unversioned Files** heading. Review the file list and press `2` then `Enter` to permanently delete the listed files.

In staging mode, `Enter` opens the staged or unstaged diff. Select lines or a hunk and press `s` or `u` to stage or unstage it. Press `3` for the HEAD, index, and worktree comparison. From a source buffer, `:GitWorkbench hunk` operates on the saved hunk at the cursor. `:GitWorkbench amend` amends HEAD, and `:GitWorkbench track-context` remembers the buffers and cursor for a changelist.

Git Workbench stores changelist membership, commit checkboxes, and drafts per worktree in Neovim’s state directory. A selective commit preserves unrelated staging and leaves the working files as saved. If the commit selection overlaps existing staging that Git Workbench cannot reconcile, the plugin prompts you to review the file in staging mode. After a successful local commit, a failed push can be retried from the push preview.

## Other workflows

Use `:GitWorkbench actions` or command completion to find actions by name.

| Area | Actions |
| --- | --- |
| Repositories | `init`, `clone`, `repositories`, `commit-repositories`, `push-repositories`, `branches`, `recent-branches`, `remotes`, `worktrees`, `submodules`, `fetch`, `pull` |
| Local changes | `stash`, `shelve`, `shelves`, `export-patch`, `apply-patch`, `rollback`, `ignored`, `ignore-file` |
| Conflicts | `resolve`, `operation-state` |
| History | `log`, `file-history`, `blame`, `compare-revisions`, `rebase-interactive` |
| GitHub and GitLab | `reviews`, `create-review`, `share-repository`, `open-remote`, `review-comments` |

The log opens commit diffs and offers cherry-pick, revert, branch and tag creation, reset, and push through a selected commit. Interactive rebase runs Git in a Neovim terminal with the configured Git sequence editor. Review queues provide request details, commits, files, timelines, browser links, checkout, review worktrees, inline comments and suggestions, draft review submission, and merge or close actions. Review checkouts mark changes and comments in the source gutter. Use `review-comments` to read comments on the current line. The provider enforces repository permissions and branch rules. [IntelliJ IDEA Git workflows](https://www.jetbrains.com/help/idea/using-git-integration.html) · [GitHub reviews](https://www.jetbrains.com/help/idea/work-with-github-pull-requests.html) · [GitLab reviews](https://www.jetbrains.com/help/idea/work-with-gitlab-merge-requests.html)

## Configuration

```lua
require('git_workbench').setup({
  side = 'left',
  width = 38,
  gutter = true,
  debounce_ms = 250,
  max_diff_bytes = 2 * 1024 * 1024,
  protected_branches = { '^main$', '^master$' },
  review_hosts = {
    ['github.example.com'] = 'github',
    ['gitlab.example.com'] = 'gitlab',
  },
})
```

Additional options include `git` for the Git executable, `state_dir` for an alternate state directory, and `repositories` for paths to include in the repository picker. Protected branch patterns are Lua patterns. `review_hosts` can use `{ provider = 'gitlab', hostname = 'gitlab.example.com' }` when an SSH remote host differs from its API host.

The Changes panel docks at the configured edge. Set `width` to a column count or a function that returns the maximum width for the current layout.

`checks` accepts entries with `name`, `command`, optional `phase` (`'before'` or `'after'`), and optional `timeout` in milliseconds. Use an argument array or a function that receives `{ root, paths, oid, message }` and returns an argument array. Each check runs from the repository root and receives the selected paths as NUL-delimited input. Returning `nil` skips that check. Before checks can stop a commit. After checks report failures with the commit ID available to the command as `GIT_WORKBENCH_COMMIT`.

## Verification and parity

Run the test suite from the plugin directory.

```sh
nvim --headless -u NONE -i NONE -l tests/integration.lua
nvim --headless -u NONE -i NONE -l tests/ui.lua
```

| IntelliJ IDEA workflow | Verification |
| --- | --- |
| Changelists, partial commits, commit and push | Windows integration tests compare HEAD, the index, and working files. The suite restarts Neovim to verify persistence and tests a bare remote, a rejected push, a failing hook, and interrupted-commit recovery. The UI test exercises the real Neovim command and mappings. |
| Repository operations, shelves, and history | Linked worktrees, selective shelves, partial staging, and opening the log are covered by Windows tests. Additional operations use Git directly. |
| GitHub and GitLab review | Local tests cover remote detection, CLI request construction, and diff positions. Authenticated end-to-end verification is still open. GitLab viewed markers are local to the plugin. |

Outstanding parity work includes IntelliJ’s specialized inspection and deployment integrations, multiline review comments, and provider-specific review controls. The Linux and macOS test runs are also outstanding.
