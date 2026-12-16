# fork-tools

Proposes the newest upstream state of a fork as a pull request, with the risky parts of the change
listed in the pull request text. **By default it never merges and never pushes to the fork's base
branch**: the only ref it writes is `upstream-sync/<date>`, and a person merges the pull request.
A fork can opt in to [auto-merge](#auto-merge) of clean syncs.

## How it works

A reusable workflow (`.github/workflows/upstream-sync.yml`) is called from a small workflow in each
fork (schedule daily, plus `workflow_dispatch`). `sync.sh` does the work:

1. Fetch the upstream default branch. Nothing new compared with the base branch: the run ends green.
2. Otherwise merge it into `upstream-sync/<date>` (a conflict is committed as markers and listed).
3. Open a pull request against the base branch. If a sync pull request is already open, its branch
   is rebuilt from the current base and the newest upstream and its text is replaced (nothing changes
   if it already carries both). A branch with commits by a person is left alone.
4. Push only through `push_sync_branch`, which refuses every ref outside `upstream-sync/*`.
5. Only with `auto_merge: true`: merge the pull request if no blocker applies (see [Auto-merge](#auto-merge)).

The pull request text lists the upstream commits, the changed files, the guardrail findings and the
result of the fork's `tools/fork-guard.sh` on the merged tree (taken from the pre-merge tree, so a
merge cannot swap the checker; with `auto_merge: true` a merge that changes `tools/fork-guard.sh` at all is blocked, see blocker b). Changes to `.github/workflows/` are left out of the branch (the
workflow token may not push them) and listed.

## Guardrails (they report; with `auto_merge: true` some of them also block the merge)

| Check | Script | Reports |
|---|---|---|
| hook texts | `hook-text-diff.sh` | files of the fork's list `tools/hook-text-paths.txt` that differ (title gets `[hook texts changed]`) |
| capabilities and patterns | `capability-diff.sh` | see below |
| fork patches | the fork's `tools/fork-guard.sh` | pass/fail on the merged tree (title gets `[fork-guard failed]`) |
| conflicts | `version-conflict.sh` | conflicted files; manifests whose conflict is only `version` lines are labelled |

`tools/hook-text-paths.txt` lives in the fork and is versioned with it: one git glob per line
(`hooks/**`, `**/hooks.json`), `#` starts a comment. The list is read from the tree before the merge,
so an upstream change cannot shorten it. A fork without the file gets a note in the pull request.

### `capability-diff.sh`

Per plugin path, comparing the base branch with the merge result:

- added or changed `hooks/hooks.json`, `.mcp.json`; `hooks`, `mcpServers`, `lspServers`, `commands`, `agents`, `outputStyles` changed inside `plugin.json` / `marketplace.json`
- new files below `hooks/`, `commands/`, `agents/`
- `package.json` changes in scripts, dependencies, bin
- front matter lines `allowed-tools:`, `hooks:`, `permissionMode:` or `bypassPermissions` added to prompt files
- binary files other than images, fonts, pdf; symlinks; files that became executable
- ADDED lines of code and script files (by extension, `Makefile`, `Dockerfile`, `package.json`, or a `#!` first line) matching:
  `fetch(`, `http://`, `https://`, `curl`, `wget`, `child_process`, `spawn(`, `spawnSync(`, `exec(`, `execSync(`, `execFile(`, `eval(`, `new Function`, `npx`, `pip install`, `base64 -d`, `Bun.spawn`, `Bun.$`, `Deno.run`, `Deno.Command`, `subprocess`, `os.system`
- anywhere in the repository: changes to `tools/fork-guard.sh` and `.github/workflows/`

## Auto-merge

Opt-in per fork with the input `auto_merge: true` (default `false`; with `false` the behaviour is
exactly the one above). After the sync pull request is created or updated, `sync.sh` merges it into the
base branch **only if none of these blockers applies**:

| | Blocker | Check |
|---|---|---|
| a | merge conflict, also when only version lines conflict | the merge itself |
| b | `fork-guard` failed on the merged tree, **or** the fork has no `tools/fork-guard.sh`, **or** the merge removes it (a missing guard blocks, it does not pass), **or** the merge changes it in any way (content, mode, deletion; `git diff --quiet --no-renames <base> <result> -- tools/fork-guard.sh`; a failing diff is `check failed`) | `tools/fork-guard.sh` from the pre-merge tree, run the way its shebang says (not under `sh`), in an export of the merged tree without `.git`, with an empty environment (no `GH_TOKEN`) and an empty `HOME` |
| c | a plugin manifest changed by the merge is not exactly one JSON value (empty, several values or invalid): `plugin.json`, `marketplace.json`, `hooks.json`, `.mcp.json`, `package.json` inside `plugin_paths` or below any `.claude-plugin/` directory | `jq -e -s 'length == 1'` on each added or changed file of the merge result |
| d | upstream changed files below `.github/workflows/` (they are withheld from the branch) | the withhold step |
| e | the sync branch carries a commit that is neither an upstream commit nor authored **and** committed by the workflow bot (the existing "left alone" case; a cherry-pick or amend by a person changes the committer) | `git log` of the branch minus the base and the fetched upstream |
| f | the pull request is not the state this run checked: a draft, another target branch, a head that is not the pushed commit, a base branch that moved on origin since the checks ran, or a state that cannot be read | `gh pr view --json state,baseRefName,headRefOid,isDraft,...` and `git ls-remote origin <base>` right before the merge, plus `--match-head-commit` on the merge |

Every check fails closed: a `git`, `jq` or `gh` call that cannot be read is not "nothing found". Before any
write it ends the run (`check failed: ...`); after the pull request exists it is a blocker with the same text.
Prerequisite: the repository setting **Allow auto-merge** must be off. The run does not handle GitHub's native auto-merge
(a pull request on which it was set would merge a blocked head on its own). With `auto_merge: true` it reads
`gh api repos/<repo> --jq .allow_auto_merge` before anything is pushed or edited; only exactly `false` passes. `true`, empty or
unreadable ends the run red (`check failed`, decision `check-failed`) and nothing is written. A dry run does not read it.
A pull request that somebody else merged or closed in the meantime is not reported as blocked: the run fails with the decision
`already-merged` / `pr-closed`, and an unreadable pull request state after the push fails it with `check-failed`.
`tools/fork-guard.sh` only counts as a regular file (mode 100644 or 100755); a directory, symlink or submodule of that name blocks.

Hook-text and capability findings do **not** block; they stay in the pull request text.

- The merge is `gh pr merge <n> --merge --match-head-commit <sha>`: a merge commit, never squash or
  rebase, so the upstream commit SHAs survive. No bypass flag is used. If GitHub refuses (branch
  protection, required checks), the run fails with that message and nothing else is tried. Afterwards the
  pull request is read back: only `MERGED` with a merge commit counts as merged, and that commit must have exactly the
  parents [the base SHA the checks ran against, the pushed head]; anything else ends the run red with the decision
  `merged-unexpected` and both parent lists in the summary (detection after the fact, not prevention). The merge commit
  must also be an ancestor of a freshly fetched `origin/<base>`; otherwise the decision is `merged-unexpected` as well. If that
  fetch or a read fails, the decision is `check-failed` (the pull request is merged, the run could not verify it).
  A call that returns while the pull request is still open (merge queue) ends the run red with the decision
  `merge-queued`; any other outcome without a merge is `merge-failed`; a call that failed but whose pull request reads back
  as merged counts as merged (and is checked the same way).
- A blocked pull request stays open; its title gets `[auto-merge blocked]` and its text lists the
  blockers. The same goes to the job summary (`GITHUB_STEP_SUMMARY`). The decision output is `merged`,
  `pr-blocked` or `merge-failed` (instead of `pr-created` / `pr-updated`). Blocker e leaves the pull
  request untouched as before (decision `pr-human-edits`, title and text unchanged); only the job summary says so.
- `contents: write` lets the token write to the base branch. With auto-merge on, the only call in
  `sync.sh` that does is `gh pr merge`; the one `git push` stays limited to `upstream-sync/*`. As before,
  that is guaranteed by the code and the tests, not by the token.

Limits of auto-merge:

- It protects against a sync with a conflict, a broken patch, a broken manifest or foreign commits
  landing on the base branch unreviewed. It does **not** judge what upstream changed: a malicious
  upstream passes this gate. What runs on hosts has to be covered downstream (a separate pin with its own check).
- Only manifests the merge added or changed are parsed; an already broken manifest that upstream does not touch is not reported.
- `plugin_paths` entries are normalised by one function (`paths.sh`, used by the capability scan and the manifest check):
  `plug/.`, `./plug//` and `plug/` mean `plug`. Absolute paths, `..`, glob characters and a leading `:` (also one that only appears after dropping `./`) fail the run.
- Race: the checks and the merge are not one atomic step. `--match-head-commit` pins the head, but GitHub merges
  into the base branch as it is at that moment; a commit that lands on the base between the last read and the merge is
  merged with the sync (for example two changes that are fine alone and break the fork patch together). The window is
  seconds. The parent check after the merge detects such a case (`merged-unexpected`); it does not undo or prevent it.
- Commit identities are not authenticated: a person who sets the bot's name and email as author and committer is read as the bot.
  Commits are not required to be signed. The rule only keeps honest edits of the sync branch from being overwritten.
- If upstream rewrites its history, commits of the old upstream are no longer upstream commits: the sync branch then reads as
  edited by a person and is left alone (decision `pr-human-edits`).
- With `auto_merge: false` (and for a `pr-unchanged` pull request) the script does not look at GitHub's own auto-merge setting.
- An open pull request that already carries upstream and the base (`pr-unchanged`) is not merged by that
  run, because its head was not pushed by it (blocker f). It is merged on the next run with a newer upstream,
  or by a person. The same holds for a pull request whose merge was refused.
- No retry and no `--auto`: if required checks are still running, GitHub refuses and the run fails.

## Caller

```yaml
name: upstream-sync
on:
  schedule:
    - cron: '17 4 * * *'
  workflow_dispatch:
    inputs:
      base:
        description: Branch the pull request targets (default main)
        default: main
permissions: {}
jobs:
  sync:
    permissions:
      contents: write
      pull-requests: write
    uses: <owner>/fork-tools/.github/workflows/upstream-sync.yml@<full commit sha>
    with:
      upstream: owner/repo
      base: ${{ inputs.base || 'main' }}
      plugin_paths: |
        plugins/example
      auto_merge: true   # opt-in; omit for "pull request only"
```

The fork needs "Allow GitHub Actions to create and approve pull requests". The token needs
`contents: write` to push the sync branch; GitHub cannot scope that to one branch, so the guarantee
that `main` stays untouched (without `auto_merge`) or is written only by `gh pr merge` (with it) is
`push_sync_branch` plus the tests, not the token.

To try the workflow against an artificially old state, push a branch whose content is older than
upstream and dispatch with `base` set to it: the pull request targets that branch.

## Limits

This is a tripwire for the obvious, not a review.

- Pattern matching sees text, not behaviour: obfuscated or assembled strings (`"fe" + "tch"`), `import()` of remote code, or a changed argument to an existing call are not caught. `exec(` also matches `RegExp.exec(`; false positives only cost reading time.
- Only added lines are inspected, only inside `plugin_paths`, and not in Markdown. Prose that instructs a model is only flagged when it sits in the hook-text list.
- Changed lockfiles and vendored dependencies are not read.
- The PR text is cut at fixed sizes (findings 20000 characters, commits 100, files 300).
- A closed sync pull request is not reopened; the next run with new upstream commits opens a new one.

## Tests

`bash tests/test.sh` builds throw-away repositories (and a stub `gh`) and holds every guardrail
against a failing and a passing case; each sync case also checks that the origin's `main` did not move.
The auto-merge cases cover each blocker a-f (no merge call, `main` unmoved, title and text), the
success case (merge commit, `--merge --match-head-commit <pushed sha>`, upstream SHAs on `main`),
a refused merge, and the default (`auto_merge` off: no merge call). The stub `gh` really merges into the
origin, so a missing blocker moves `main` and turns the case red.
