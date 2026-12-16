#!/usr/bin/env bash
# sync.sh - proposes the upstream default branch to a fork as a pull request. By default it
# never merges: it never pushes to the fork's base branch, the only ref it writes is
# upstream-sync/<date>, and a person merges the pull request.
# With AUTO_MERGE=1 (opt-in per fork) it merges that pull request itself, but only when no
# blocker applies, and only through `gh pr merge --merge --match-head-commit <pushed sha>`
# (a merge commit, so the upstream SHAs survive). It still pushes nothing but upstream-sync/*.
# Blockers (any one leaves the pull request open, title gets [auto-merge blocked]):
#   a merge conflict (even in version lines only)      b fork-guard failed, missing or changed by upstream
#   c invalid JSON in a changed manifest               d upstream changed .github/workflows/
#   e the sync branch carries commits by a person      f the PR is not the state this run checked
#     (a draft, another target branch, a head that is not the pushed commit, a base branch that
#     moved since the checks ran, a repository that allows GitHub's own auto-merge); a check
#     that cannot be read blocks as well
# A PR that is already merged or closed, an unreadable PR state, a refused or queued merge and a
# merge commit with other parents than [checked base, pushed head] fail the run.
# Hook-text and capability findings do not block; they stay in the pull request text.
#
# Run from the root of the fork checkout (full history, base branch checked out).
# Input (environment):
#   UPSTREAM         owner/repo of the upstream            (required unless UPSTREAM_URL)
#   BRANCH           upstream branch (default: the upstream's default branch)
#   BASE             fork branch the pull request targets  (default: main)
#   PLUGIN_PATHS     newline-separated paths scanned by capability-diff.sh (default: .)
#   HOOK_PATHS_FILE  the fork's hook-text path list         (default: tools/hook-text-paths.txt)
#   AUTO_MERGE       1/true merges a pull request without blockers (default: 0/false)
#   REPO             owner/repo of the fork                (default: $GITHUB_REPOSITORY)
#   UPSTREAM_URL     overrides the clone URL (tests)
#   DRY_RUN=1        build and print everything, push and open nothing
#
# Result (last line "DECISION=<x>", also written to $GITHUB_OUTPUT with pr_url):
#   nothing          upstream has nothing new
#   pr-created       new branch and pull request
#   pr-updated       the open sync pull request got the newer upstream state
#   pr-unchanged     the open sync pull request already carries upstream and the base
#   pr-human-edits   the open sync branch has commits by a person; left alone
# With AUTO_MERGE=1 the outcomes pr-created / pr-updated become:
#   merged           the pull request was merged (pr_url set)
#   pr-blocked       a blocker applies; the pull request stays open (pr_url set)
#   merge-failed     gh pr merge refused (e.g. branch protection); the run fails, nothing else is tried
#   merge-queued     gh pr merge returned but the pull request is still open (merge queue); the run fails
#   merged-unexpected the merge commit's parents are not [checked base, pushed head], or it is not in the
#                    freshly fetched base branch; the run fails
#   already-merged / pr-closed   the pull request was merged / closed by somebody else; the run fails
#   check-failed     a check could not be made (the repository's allow_auto_merge setting, read before any write;
#                    the pull request state after the push; the merge commit after the merge); the run fails
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=paths.sh
. "$here/paths.sh"
base_branch=${BASE:-main}
up_branch=${BRANCH:-}
hook_list=${HOOK_PATHS_FILE:-tools/hook-text-paths.txt}
repo=${REPO:-${GITHUB_REPOSITORY:-}}
dry=${DRY_RUN:-0}
bot_name='github-actions[bot]'
bot_email='41898282+github-actions[bot]@users.noreply.github.com'
workdir=$(mktemp -d)
trap 'rm -rf "$workdir" .fork-guard-run' EXIT

die() { echo "sync: $*" >&2; exit 1; }
decide() {
  echo "DECISION=$1"
  if [ -n "${GITHUB_OUTPUT:-}" ]; then
    echo "decision=$1" >>"$GITHUB_OUTPUT"
    [ -z "${2:-}" ] || echo "pr_url=$2" >>"$GITHUB_OUTPUT"
  fi
}
summary() { [ -z "${GITHUB_STEP_SUMMARY:-}" ] || printf '%s\n' "$*" >>"$GITHUB_STEP_SUMMARY"; }

# Auto-merge blockers, one entry per reason: block <letter a-f> <text>.
blockers=()
block() { blockers+=("**$1** $2"); }

# (e) the sync branch ($1 = its remote tip) holds a commit this sync did not make: one that is
#     neither an upstream commit nor authored AND committed by the workflow bot (a cherry-pick or
#     an amend by a person changes the committer; a fast-forward to upstream adds only upstream
#     commits). Returns 0 = a person's commit is there, 1 = none; a read error ends the run.
human_edits() {
  local out ae ce
  out=$(git log --format='%H %ae %ce' "$1" --not "$base" "$up") || die "check failed: cannot read the commits of $1"
  [ -n "$out" ] || return 1
  while read -r _ ae ce; do
    { [ "$ae" = "$bot_email" ] && [ "$ce" = "$bot_email" ]; } || return 0
  done <<<"$out"
  return 1
}

# (c) one of the five plugin manifests, inside plugin_paths or below a .claude-plugin/ directory.
manifest_in_scope() {
  case ${1##*/} in plugin.json | marketplace.json | hooks.json | .mcp.json | package.json) ;; *) return 1 ;; esac
  case "/$1" in */.claude-plugin/*) return 0 ;; esac
  local p
  for p in "${paths[@]}"; do
    [ "$p" != . ] || return 0
    case $1 in "$p" | "$p"/*) return 0 ;; esac
  done
  return 1
}
# Manifests the merge added or changed, one line each: the path when it is not exactly one JSON
# value (empty, several values or invalid), "!<what>" when a read failed (that blocks as well).
check_manifests() {
  local f rc tmp=$workdir/manifest.json
  git diff --no-renames --name-only -z --diff-filter=d "$base" HEAD >"$workdir/changed.z" \
    || { echo "!cannot list the files changed by the merge"; return 0; }
  while IFS= read -r -d '' f; do
    manifest_in_scope "$f" || continue
    git show "HEAD:$f" >"$tmp" || { echo "!cannot read $f"; continue; }
    rc=0
    jq -e -s 'length == 1' "$tmp" >/dev/null 2>&1 || rc=$?
    case $rc in 0) ;; 1 | 2) printf '%s\n' "$f" ;; *) echo "!jq failed on $f (exit $rc)" ;; esac
  done <"$workdir/changed.z"
}

# What tools/fork-guard.sh is in a tree: none, file (a regular blob, mode 100644 or 100755) or
# other (directory, symlink, submodule).
guard_kind() {
  local line mode type
  line=$(git ls-tree "$1" -- tools/fork-guard.sh) || die "check failed: cannot read the tree of $1"
  [ -n "$line" ] || { echo none; return 0; }
  read -r mode type _ <<<"${line%%$'\t'*}"
  case "$mode $type" in "100644 blob" | "100755 blob") echo file ;; *) echo other ;; esac
}

# True when origin has the branch; a failed listing ends the run (it must not read as "free").
remote_has_branch() {
  local o
  o=$(git ls-remote --heads origin "refs/heads/$1") || die "check failed: cannot list the branches of origin"
  [ -n "$o" ]
}

# The one place that writes to the remote. Anything but a sync branch is refused.
push_sync_branch() { # branch expected-remote-sha (empty = must not exist yet)
  case "$1" in upstream-sync/*) ;; *) die "refusing to push '$1': only upstream-sync/* may be written" ;; esac
  [ "$1" != "$base_branch" ] || die "refusing to push '$1': it is the base branch"
  # No leading plus on the refspec: it overrides the lease. The lease alone allows the rewrite
  # of the branch we read, and only of that one.
  git push "--force-with-lease=refs/heads/$1:$2" origin "refs/heads/$1:refs/heads/$1"
}

[[ $base_branch =~ ^[A-Za-z0-9._/-]+$ ]] || die "bad base branch name: $base_branch"
case ${AUTO_MERGE:-0} in
  1 | true) auto=1 ;;
  0 | false | "") auto=0 ;;
  *) die "AUTO_MERGE must be 1/true or 0/false, got '${AUTO_MERGE}'" ;;
esac
[ "$auto" = 0 ] || command -v jq >/dev/null || die "AUTO_MERGE needs jq"
if [ -z "${UPSTREAM_URL:-}" ]; then
  [[ ${UPSTREAM:-} =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]] || die "UPSTREAM must be owner/repo"
  UPSTREAM_URL=https://github.com/$UPSTREAM.git
fi
[ "$dry" = 1 ] || [ -n "$repo" ] || die "REPO or GITHUB_REPOSITORY required"

paths=()
while IFS= read -r line; do
  line=${line#"${line%%[![:space:]]*}"}
  line=${line%"${line##*[![:space:]]}"}
  [ -z "$line" ] || paths+=("$(normalize_plugin_path "$line")") || die "bad plugin_paths entry '$line' (absolute, '..', glob or empty)"
done <<<"${PLUGIN_PATHS:-}"
[ ${#paths[@]} -gt 0 ] || paths=(.)

[ "$(git rev-parse --abbrev-ref HEAD)" = "$base_branch" ] || die "checkout is not on $base_branch"
export GIT_AUTHOR_NAME=$bot_name GIT_COMMITTER_NAME=$bot_name
export GIT_AUTHOR_EMAIL=$bot_email GIT_COMMITTER_EMAIL=$bot_email
base=$(git rev-parse HEAD)

# The checkout step leaves a token header for github.com; upstream needs none.
ugit() { git -c 'http.https://github.com/.extraheader=' "$@"; }
if [ -z "$up_branch" ]; then
  up_branch=$(ugit ls-remote --symref "$UPSTREAM_URL" HEAD | awk '/^ref:/ { sub("refs/heads/", "", $2); print $2; exit }')
  [ -n "$up_branch" ] || die "could not resolve the upstream default branch"
fi
ugit fetch -q --no-tags "$UPSTREAM_URL" "+refs/heads/$up_branch:refs/remotes/sync-upstream/$up_branch"
up=$(git rev-parse "refs/remotes/sync-upstream/$up_branch^{commit}")
short=${up:0:12}

if git merge-base --is-ancestor "$up" "$base"; then
  echo "Nothing new upstream ($short is already contained in $base_branch)."
  summary "Nothing new upstream (\`$short\`)."
  decide nothing
  exit 0
fi

# GitHub's own auto-merge would merge a head on its own, also one this run found blocked. With
# AUTO_MERGE the repository setting must be exactly `false`, and it is read before anything is
# sent to the origin or edited; true, empty or unreadable ends the run.
if [ "$auto" = 1 ] && [ "$dry" != 1 ]; then
  allow_auto=$(gh api "repos/$repo" --jq .allow_auto_merge) || allow_auto="(unreadable)"
  if [ "$allow_auto" != false ]; then
    summary "check failed: the repository setting allow_auto_merge is \`$allow_auto\`, it must be \`false\` for AUTO_MERGE; nothing was written."
    decide check-failed
    die "check failed: repository setting allow_auto_merge is '$allow_auto', must be false for AUTO_MERGE (nothing written)"
  fi
fi

# An open sync pull request is updated, otherwise a new branch is cut.
pr_num=""
sb=""
if [ "$dry" != 1 ]; then
  # Only a pull request from this repository, and never one whose head is the base branch itself.
  prs=$(gh pr list -R "$repo" --base "$base_branch" --state open --limit 100 --json number,headRefName,isCrossRepository)
  sel='[.[] | select((.headRefName | startswith("upstream-sync/")) and .isCrossRepository == false and .headRefName != $base)][0]'
  pr_num=$(jq -r --arg base "$base_branch" "$sel.number // empty" <<<"$prs")
  sb=$(jq -r --arg base "$base_branch" "$sel.headRefName // empty" <<<"$prs")
fi
remote_sha=""
if [ -n "$sb" ]; then
  git fetch -q origin "+refs/heads/$sb:refs/remotes/origin/$sb"
  remote_sha=$(git rev-parse "refs/remotes/origin/$sb")
  if human_edits "$remote_sha"; then
    echo "$sb carries commits by a person; not touching it."
    summary "Pull request #$pr_num carries commits by a person; the sync leaves it alone."
    [ "$auto" = 0 ] || summary "Auto-merge blocked (e): not merged."
    decide pr-human-edits
    exit 0
  fi
  if git merge-base --is-ancestor "$up" "$remote_sha" && git merge-base --is-ancestor "$base" "$remote_sha"; then
    echo "Pull request #$pr_num already carries upstream $short and the current $base_branch."
    summary "Pull request #$pr_num is up to date (\`$short\`)."
    decide pr-unchanged
    exit 0
  fi
else
  sb=upstream-sync/$(date -u +%F)
  if [ "$dry" != 1 ]; then
    first=$sb; n=1
    while remote_has_branch "$sb"; do
      n=$((n + 1)); [ "$n" -le 50 ] || die "no free branch name below $first"
      sb=$first-$short; [ "$n" -eq 2 ] || sb=$sb-$n
    done
  fi
fi

findings=$workdir/findings.md
: >"$findings"
note() { printf '%s\n' "$*" >>"$findings"; }
nhits=0

git checkout -q -B "$sb" "$base"
msg="chore(sync): merge upstream $short"
if ! git merge --no-edit -m "$msg" "$up" >"$workdir/merge.log" 2>&1; then
  conflicts=$(git diff --name-only --diff-filter=U)
  [ -n "$conflicts" ] || { cat "$workdir/merge.log" >&2; die "merge failed without conflicts"; }
  note "- **Merge conflict.** The branch carries the conflict markers as committed text; resolve them before merging. Files:"
  nhits=$((nhits + 1))
  block a "Merge conflict: the branch carries conflict markers."
  while IFS= read -r c; do
    kind=""
    if bash "$here/version-conflict.sh" "$c"; then kind=" (version lines only)"; fi
    case "$(basename "$c")" in plugin.json | *.plugin.json | marketplace.json) kind="${kind:- (manifest, not only version lines)}" ;; esac
    note "  - \`$c\`$kind"
  done <<<"$conflicts"
  git add -A
  git commit -q -m "$msg (conflict markers committed, do not merge as is)"
fi

git diff --no-renames --name-status "$base" HEAD >"$workdir/files.txt"

# GITHUB_TOKEN may not create or change workflow files; keep the fork's own.
wf=$(git diff --name-only "$base" HEAD -- .github/workflows)
if [ -n "$wf" ]; then
  while IFS= read -r w; do
    if git cat-file -e "$base:$w" 2>/dev/null; then git checkout -q "$base" -- "$w"; else git rm -q -f -- "$w"; fi
  done <<<"$wf"
  git commit -q -m "chore(sync): withhold upstream workflow changes"
  block d "Upstream changed \`.github/workflows/\`; the changes are withheld and need a person."
  note "- **Upstream changed workflow files.** They are withheld from this branch (the workflow token cannot push them); apply by hand if wanted:"
  nhits=$((nhits + 1))
  while IFS= read -r w; do note "  - \`$w\`"; done <<<"$wf"
fi

# (1) hook texts: files a hook puts in front of the model
set +e
hout=$(bash "$here/hook-text-diff.sh" "$base" HEAD "$hook_list")
hrc=$?
set -e
hook_hit=0
case $hrc in
  0) ;;
  1) hook_hit=1; nhits=$((nhits + 1)); note "- **Hook texts changed** (list: \`$hook_list\`):"; note ""; note "$hout" ;;
  3) note "- This fork has no hook-text path list (\`$hook_list\`); changes to hook texts are not flagged." ;;
  *) die "hook-text-diff failed (exit $hrc)" ;;
esac

# (2) new capabilities and patterns
set +e
cout=$(bash "$here/capability-diff.sh" "$base" HEAD "${paths[@]}")
crc=$?
set -e
case $crc in
  0) ;;
  1) nhits=$((nhits + 1))
     note "- **Capability diff found changes:**"; note ""
     if [ "${#cout}" -gt 20000 ]; then cout="${cout:0:20000}"$'\n'"... (cut at 20000 characters; run capability-diff.sh for the rest)"; fi
     note "$cout" ;;
  *) die "capability-diff failed (exit $crc)" ;;
esac

# (3) the fork's own guard, taken from the pre-merge tree so that upstream cannot swap
#     the checker; it runs against the merged tree.
guard_state=none
guard_out=""
pre_kind=$(guard_kind "$base")
if [ "$pre_kind" = other ]; then
  guard_state=FAILED; nhits=$((nhits + 1)); guard_out="tools/fork-guard.sh in $base_branch is not a regular file"
  block b "\`tools/fork-guard.sh\` in \`$base_branch\` is not a regular file (directory, symlink or submodule)."
elif [ "$pre_kind" = file ]; then
  # The guard gets no way to write: it runs in an export of the merged tree (no .git, so no
  # credentials from the checkout step) with an empty environment (no GH_TOKEN) and an empty HOME.
  gdir="$workdir/guard-tree"
  mkdir -p "$gdir/.fork-guard-run" "$gdir/home"
  git archive HEAD | tar -x -C "$gdir" || die "check failed: cannot export the merged tree for the guard"
  git show "$base:tools/fork-guard.sh" >"$gdir/.fork-guard-run/fork-guard.sh"
  chmod +x "$gdir/.fork-guard-run/fork-guard.sh"
  # Run it the way its shebang says (not under sh): a bash guard must not pass by accident.
  if guard_out=$(cd "$gdir" && env -i PATH="$PATH" HOME="$gdir/home" LANG=C.UTF-8 GIT_CONFIG_NOSYSTEM=1 \
    ./.fork-guard-run/fork-guard.sh 2>&1); then guard_state=passed; else
    guard_state=FAILED; nhits=$((nhits + 1))
    block b "fork-guard failed on the merged tree."
  fi
  rm -rf "$gdir"
  # The copy from the pre-merge tree passes even when the merge deleted the guard itself.
  post_kind=$(guard_kind HEAD)
  [ "$post_kind" != none ] || block b "The merge removes \`tools/fork-guard.sh\`; a result without a guard is not merged."
  [ "$post_kind" != other ] || block b "The merge turns \`tools/fork-guard.sh\` into something other than a regular file."
  # A changed guard (content, mode or deletion) is a change of the checker itself: a person looks at it.
  grc=0
  git diff --quiet --no-renames "$base" HEAD -- tools/fork-guard.sh || grc=$?
  case $grc in
    0) ;;
    1) block b "fork-guard changed by upstream: \`tools/fork-guard.sh\` differs between \`$base_branch\` and the merge result."
       note "- **Upstream changed \`tools/fork-guard.sh\`** (content, mode or deletion); the guard that ran is the one from \`$base_branch\`."
       nhits=$((nhits + 1)) ;;
    *) die "check failed: cannot compare tools/fork-guard.sh between $base_branch and the merge result" ;;
  esac
else
  block b "The fork has no \`tools/fork-guard.sh\`; a missing guard blocks, it does not pass."
fi

# (c) manifests changed by the merge must still parse (only checked when auto-merge is on)
if [ "$auto" = 1 ]; then
  bad_json=$(check_manifests)
  if [ -n "$bad_json" ]; then
    while IFS= read -r m; do
      case $m in
        '!'*) block c "check failed: ${m#!}." ;;
        *) block c "Not exactly one JSON value in \`$m\`." ;;
      esac
    done <<<"$bad_json"
  fi
fi

ncommits=$(git rev-list --no-merges --count "$base..$up")
nfiles=$(wc -l <"$workdir/files.txt" | tr -d ' ')
[ -s "$findings" ] || note "None."
{
  if [ "$auto" = 1 ]; then
    echo "Upstream \`$short\` (\`$up_branch\`) merged into \`$sb\`. Auto-merge is on for this fork: a pull request without blockers is merged into \`$base_branch\` with a merge commit."
  else
    echo "Upstream \`$short\` (\`$up_branch\`) merged into \`$sb\`. **Nothing was merged into \`$base_branch\`:** a person reviews and merges this pull request."
  fi
  echo
  echo "| | |"
  echo "|---|---|"
  echo "| Upstream commits | $ncommits |"
  echo "| Files changed | $nfiles |"
  echo "| Guardrail hits | $nhits |"
  echo "| Hook texts changed | $([ "$hook_hit" = 1 ] && echo YES || echo no) |"
  echo "| fork-guard on the merged tree | $guard_state |"
  [ "$auto" = 0 ] || echo "| Auto-merge blockers | ${#blockers[@]} |"
  echo
  if [ "$auto" = 1 ]; then
    echo "## Auto-merge"
    echo
    if [ "${#blockers[@]}" -gt 0 ]; then
      echo "**Blocked.** The pull request stays open for a person. Blockers:"
      echo
      printf -- '- %s\n' "${blockers[@]}"
    else
      echo "No blocker applies; the run merges the pull request if its head is still the pushed commit."
    fi
    echo
  fi
  echo "## Guardrail findings"
  echo
  cat "$findings"
  echo
  echo "## fork-guard on the merged tree"
  echo
  case $guard_state in
    none) echo "This fork has no \`tools/fork-guard.sh\`." ;;
    passed) echo "Passed:"; echo; echo '````'; printf '%s\n' "$guard_out" | { head -n 20; cat >/dev/null; } | cut -c1-200; echo '````' ;;
    FAILED) echo "**Failed:**"; echo; echo '````'; printf '%s\n' "$guard_out" | { head -n 20; cat >/dev/null; } | cut -c1-200; echo '````' ;;
  esac
  echo
  echo "## Upstream commits"
  echo
  echo '````'
  # git itself stops after 100 commits, one line each: a reader that closed the pipe early made
  # git log die of SIGPIPE, and pipefail ended the whole run (exit 141)
  git -c log.showSignature=false log -n 100 --no-merges --format='%h %an: %s' "$base..$up" | cut -c1-200
  [ "$ncommits" -le 100 ] || echo "... ($ncommits commits in total)"
  echo '````'
  echo
  echo "## Changed files"
  echo
  echo '````'
  head -n 300 "$workdir/files.txt" | cut -c1-200
  [ "$nfiles" -le 300 ] || echo "... ($nfiles files in total)"
  echo '````'
} >"$workdir/body.md"

title="sync: upstream $short"
[ "$hook_hit" = 0 ] || title="$title [hook texts changed]"
[ "$guard_state" != FAILED ] || title="$title [fork-guard failed]"
[ "$auto" = 0 ] || [ "${#blockers[@]}" = 0 ] || title="$title [auto-merge blocked]"

if [ "$dry" = 1 ]; then
  cat "$workdir/body.md"
  echo "DRY RUN: would push $sb and open a pull request titled: $title"
  if [ "$auto" = 1 ]; then
    if [ "${#blockers[@]}" -gt 0 ]; then
      echo "DRY RUN: auto-merge blocked by:"; printf -- '- %s\n' "${blockers[@]}"
    else echo "DRY RUN: would auto-merge"; fi
  fi
  decide pr-created
  exit 0
fi

pushed=$(git rev-parse HEAD)
push_sync_branch "$sb" "$remote_sha"
if [ -n "$pr_num" ]; then
  gh pr edit "$pr_num" -R "$repo" --title "$title" --body-file "$workdir/body.md"
  url=$(gh pr view "$pr_num" -R "$repo" --json url --jq .url)
  echo "Updated $url"
  summary "Updated the sync pull request for \`$short\`: $url"
  decision=pr-updated
else
  url=$(gh pr create -R "$repo" --base "$base_branch" --head "$sb" --title "$title" --body-file "$workdir/body.md")
  echo "Opened $url"
  summary "Opened the sync pull request for \`$short\`: $url"
  decision=pr-created
  pr_num=${url##*/}
fi
[ "$auto" = 1 ] || { decide "$decision" "$url"; exit 0; }

# ---- auto-merge: only the pull request and the commit this run checked, read back from GitHub
[[ $pr_num =~ ^[0-9]+$ ]] || die "could not read the pull request number from '$url'"
nb_before=${#blockers[@]}
if ! state_json=$(gh pr view "$pr_num" -R "$repo" --json state,baseRefName,headRefOid,isDraft,mergeStateStatus); then
  # The head was pushed and nothing is known about its state: never an "ok" outcome.
  summary "Could not read the state of $url after the push; nothing was merged."
  decide check-failed "$url"
  die "check failed: cannot read the state of $url after the push"
fi
pr_state=$(jq -r .state <<<"$state_json")
pr_base=$(jq -r .baseRefName <<<"$state_json")
pr_head=$(jq -r .headRefOid <<<"$state_json")
pr_draft=$(jq -r .isDraft <<<"$state_json")
case $pr_state in
  MERGED)
    summary "$url is already merged (by somebody else); this run merged nothing."
    decide already-merged "$url"
    die "$url is already merged; this run did not merge it" ;;
  CLOSED)
    summary "$url was closed; this run merged nothing."
    decide pr-closed "$url"
    die "$url is closed; this run did not merge it" ;;
esac
[ "$pr_state" = OPEN ] || block f "The pull request is $pr_state, not OPEN."
[ "$pr_base" = "$base_branch" ] || block f "The pull request targets \`$pr_base\`, not \`$base_branch\`."
[ "$pr_head" = "$pushed" ] || block f "The pull request head is \`${pr_head:0:12}\`, not the pushed \`${pushed:0:12}\`."
[ "$pr_draft" = false ] || block f "The pull request is a draft."
if base_line=$(git ls-remote origin "refs/heads/$base_branch"); then
  base_now=${base_line%%[[:space:]]*}
  [ "$base_now" = "$base" ] || block f "\`$base_branch\` is \`${base_now:0:12}\` on origin, not the \`${base:0:12}\` the checks ran against."
else
  block f "check failed: cannot read \`$base_branch\` on origin."
fi
if [ "${#blockers[@]}" -gt "$nb_before" ]; then
  extra=""
  for x in "${blockers[@]:nb_before}"; do extra+="- $x"$'\n'; done
  printf '\n## Auto-merge blocked after the push\n\n%s' "$extra" >>"$workdir/body.md"
  case $title in *'[auto-merge blocked]'*) ;; *) title="$title [auto-merge blocked]" ;; esac
  gh pr edit "$pr_num" -R "$repo" --title "$title" --body-file "$workdir/body.md"
fi
if [ "${#blockers[@]}" -gt 0 ]; then
  echo "Auto-merge blocked; the pull request stays open:"
  printf -- '- %s\n' "${blockers[@]}"
  summary "Auto-merge blocked, $url stays open:"
  summary "$(printf -- '- %s\n' "${blockers[@]}")"
  decide pr-blocked "$url"
  exit 0
fi

# No bypass flags: a refusal (branch protection, required checks) fails the run. Whatever gh says,
# only the pull request read back as MERGED counts, and its merge commit must have exactly the
# parents [the base this run checked, the head it pushed].
mrc=0
gh pr merge "$pr_num" -R "$repo" --merge --match-head-commit "$pushed" || mrc=$?
after=$(gh pr view "$pr_num" -R "$repo" --json state,mergeCommit) \
  || die "check failed: cannot read $url after the merge call (gh pr merge exit $mrc)"
state_after=$(jq -r .state <<<"$after")
merge_oid=$(jq -r '.mergeCommit.oid // empty' <<<"$after")
if [ "$state_after" = MERGED ] && [ -n "$merge_oid" ]; then
  # A read error here is no verdict on the merge: it is check-failed, not merged-unexpected.
  if ! git fetch -q origin "+refs/heads/$base_branch:refs/remotes/origin/$base_branch" \
    || ! parents=$(git rev-list --parents -n1 "$merge_oid"); then
    summary "$url is merged (merge commit \`${merge_oid:0:12}\`), but this run could not verify it against \`$base_branch\` on origin."
    decide check-failed "$url"
    die "check failed: cannot fetch $base_branch or read the merge commit of $url (the pull request is merged)"
  fi
  parents=${parents#"$merge_oid"}; parents=${parents# }
  if [ "$parents" != "$base $pushed" ]; then
    summary "$url is merged, but its merge commit \`${merge_oid:0:12}\` has the parents \`$parents\`; expected \`$base $pushed\` (checked base, pushed head)."
    decide merged-unexpected "$url"
    die "$url is merged with unexpected parents: [$parents], expected [$base $pushed]"
  fi
  # The commit object may be known locally without being in the branch that was just fetched.
  anc=0
  git merge-base --is-ancestor "$merge_oid" "refs/remotes/origin/$base_branch" || anc=$?
  if [ "$anc" -eq 1 ]; then
    summary "$url is merged, but its merge commit \`${merge_oid:0:12}\` is not in \`$base_branch\` on origin."
    decide merged-unexpected "$url"
    die "$url is merged, but merge commit $merge_oid is not in $base_branch on origin"
  elif [ "$anc" -ne 0 ]; then
    summary "$url is merged, but this run could not check its merge commit against \`$base_branch\` on origin."
    decide check-failed "$url"
    die "check failed: cannot check whether merge commit $merge_oid is in $base_branch"
  fi
  echo "Merged $url (merge commit ${merge_oid:0:12}, head ${pushed:0:12})"
  summary "Merged $url into \`$base_branch\` (merge commit \`${merge_oid:0:12}\`, parents \`${base:0:12}\` and \`${pushed:0:12}\`)."
  decide merged "$url"
elif [ "$mrc" -eq 0 ] && [ "$state_after" = OPEN ]; then
  summary "$url is not merged: gh pr merge returned, but the pull request is still open (merge queue)."
  decide merge-queued "$url"
  die "gh pr merge returned for $url but it is still open (merge queue?); not reported as merged"
else
  summary "Auto-merge of $url failed (gh pr merge exit $mrc, state $state_after); nothing was merged by this run."
  decide merge-failed "$url"
  die "gh pr merge failed for $url (exit $mrc, state $state_after: branch protection or a moved head?); nothing else was tried"
fi
