#!/usr/bin/env bash
# Local tests for capability-diff.sh and sync.sh against throw-away git repos.
# Every guardrail is held against a failing case AND a passing case.
#   bash tests/test.sh
set -uo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
fail=0
pass=0

check() { # name expected actual
  if [ "$2" = "$3" ]; then pass=$((pass + 1)); echo "ok   $1"; else fail=$((fail + 1)); echo "FAIL $1 (expected '$2', got '$3')"; fi
}

# ---------------------------------------------------------------- capability-diff
cd_repo() { # builds $T/cd with a base commit; files from the base set
  rm -rf "$T/cd"; mkdir -p "$T/cd/plug/hooks" "$T/cd/other"; cd "$T/cd" || exit 1
  git init -q -b main
  echo '{"name":"p","version":"1"}' >plug/plugin.json
  echo 'export const a = 1' >plug/hooks/a.ts
  echo '{"name":"p","scripts":{"test":"x"},"dependencies":{"a":"1"}}' >plug/package.json
  echo 'readme' >plug/README.md
  echo 'x' >other/o.ts
  git add -A; git commit -qm base
}
cd_run() { # args: paths; prints exit code
  git add -A; git commit -qm change
  bash "$root/capability-diff.sh" HEAD~1 HEAD "$@" >"$T/cd.out" 2>"$T/cd.err"; echo $?
}

cd_repo; echo 'note' >>plug/README.md; check "cd: docs-only change is clean" 0 "$(cd_run plug)"
cd_repo; echo 'see https://example.com/docs' >>plug/README.md; check "cd: url in markdown is not scanned" 0 "$(cd_run plug)"
cd_repo; echo 'const b = 2' >>plug/hooks/a.ts; check "cd: harmless code line is clean" 0 "$(cd_run plug)"
cd_repo; echo '// fetchy' >>plug/hooks/a.ts; check "cd: fetchy is not fetch(" 0 "$(cd_run plug)"
cd_repo; echo 'fetch("https://example.com")' >>other/o.ts; check "cd: code outside plugin_paths is not scanned" 0 "$(cd_run plug)"
cd_repo; echo 'fetch("https://example.com")' >>other/o.ts; check "cd: same line inside plugin_paths ('.') fires" 1 "$(cd_run .)"

# every pattern of the spec, one at a time (each must fire in a code file)
i=0
while IFS= read -r line; do
  i=$((i + 1)); cd_repo; printf '%s\n' "$line" >>plug/hooks/a.ts
  check "cd: pattern fires: $line" 1 "$(cd_run plug)"
done <<'PATTERNS'
await fetch(url)
const u = "http://x"
const u = "https://x"
run curl -s x
run wget x
import cp from "node:child_process"
spawn("ls")
exec("ls")
eval(code)
const f = new Function("a")
npx some-tool
pip install requests
echo aGk= | base64 -d
Bun.spawn(["ls"])
Deno.run({cmd: []})
execSync("ls")
subprocess.run(x)
PATTERNS

# only ADDED lines count: a removed fetch( must not fire
cd_repo; echo 'fetch("https://old")' >>plug/hooks/a.ts; git add -A; git commit -qm pre
echo 'export const a = 2' >plug/hooks/a.ts
check "cd: removing a fetch( line is clean" 0 "$(cd_run plug)"

cd_repo; echo '#!/bin/sh' >plug/run; echo 'curl x' >>plug/run; check "cd: shebang file without extension is scanned" 1 "$(cd_run plug)"
cd_repo; echo '{"hooks":{}}' >plug/hooks/hooks.json; check "cd: new hooks/hooks.json fires" 1 "$(cd_run plug)"
cd_repo; echo '{"mcpServers":{}}' >plug/.mcp.json; check "cd: new .mcp.json fires" 1 "$(cd_run plug)"
cd_repo; echo '{"name":"p","version":"2","hooks":{"X":[]}}' >plug/plugin.json; check "cd: plugin.json gains hooks" 1 "$(cd_run plug)"
cd_repo; echo '{"name":"p","version":"2"}' >plug/plugin.json; check "cd: plugin.json version bump is clean" 0 "$(cd_run plug)"
cd_repo; echo '{"name":"p","mcpServers":{"s":{"command":"x"}}}' >plug/plugin.json; check "cd: plugin.json gains mcpServers" 1 "$(cd_run plug)"
cd_repo; echo '{broken' >plug/plugin.json; check "cd: plugin.json broken fires" 1 "$(cd_run plug)"
cd_repo; mkdir plug/commands; echo '# c' >plug/commands/new.md; check "cd: new command fires" 1 "$(cd_run plug)"
cd_repo; mkdir plug/agents; echo '# a' >plug/agents/new.md; check "cd: new agent fires" 1 "$(cd_run plug)"
cd_repo; echo 'export const z = 1' >plug/hooks/new.ts; check "cd: new hook file fires" 1 "$(cd_run plug)"
cd_repo; mkdir -p plug/skills/s; printf -- '---\nallowed-tools: Bash\n---\n' >plug/skills/s/SKILL.md; check "cd: skill front-matter allowed-tools fires" 1 "$(cd_run plug)"
cd_repo; mkdir -p plug/skills/s; printf -- '---\nname: s\n---\ntext\n' >plug/skills/s/SKILL.md; check "cd: plain new skill is clean" 0 "$(cd_run plug)"
cd_repo; echo '{"name":"p","scripts":{"test":"x","postinstall":"y"},"dependencies":{"a":"1"}}' >plug/package.json; check "cd: package.json new script fires" 1 "$(cd_run plug)"
cd_repo; echo '{"name":"p","version":"9","scripts":{"test":"x"},"dependencies":{"a":"1"}}' >plug/package.json; check "cd: package.json version bump is clean" 0 "$(cd_run plug)"
cd_repo; printf 'ELF\0\1\2\3\0\0' >plug/blob.bin; check "cd: new binary fires" 1 "$(cd_run plug)"
cd_repo; printf '\x89PNG\r\n\x1a\n\0\0\0' >plug/p.png; check "cd: new png is clean" 0 "$(cd_run plug)"
cd_repo; ln -s /etc/passwd plug/link; check "cd: new symlink fires" 1 "$(cd_run plug)"
cd_repo; chmod +x plug/hooks/a.ts; check "cd: exec bit set fires" 1 "$(cd_run plug)"
cd_repo; mkdir -p .github/workflows; echo 'on: push' >.github/workflows/x.yml; check "cd: workflow change fires" 1 "$(cd_run plug)"
cd_repo; mkdir tools; echo 'true' >tools/fork-guard.sh; check "cd: fork-guard change fires" 1 "$(cd_run plug)"
cd_repo; echo 'note' >>plug/README.md; check "cd: plugin path 'plug/.' is read as 'plug'" 0 "$(cd_run plug/.)"
cd_repo; check "cd: plugin path with '..' is an error (2)" 2 "$(git commit -q --allow-empty -m e; bash "$root/capability-diff.sh" HEAD~1 HEAD ../x >/dev/null 2>&1; echo $?)"
cd_repo; check "cd: absolute plugin path is an error (2)" 2 "$(git commit -q --allow-empty -m e; bash "$root/capability-diff.sh" HEAD~1 HEAD /etc >/dev/null 2>&1; echo $?)"
cd_repo; echo 'note' >>plug/README.md; check "cd: './:(top)plug' (pathspec magic after dropping ./) is an error (2)" 2 "$(git add -A; git commit -qm c; bash "$root/capability-diff.sh" HEAD~1 HEAD './:(top)plug' >/dev/null 2>&1; echo $?)"
cd_repo; check "cd: unknown plugin path is an error (2)" 2 "$(git commit -q --allow-empty -m e; bash "$root/capability-diff.sh" HEAD~1 HEAD nope >/dev/null 2>&1; echo $?)"
cd_repo; check "cd: bad ref is an error (2)" 2 "$(bash "$root/capability-diff.sh" nope HEAD plug >/dev/null 2>&1; echo $?)"


# ---------------------------------------------------------------- hook-text-diff.sh
ht_repo() {
  rm -rf "$T/ht"; mkdir -p "$T/ht/tools" "$T/ht/hooks" "$T/ht/skills" "$T/ht/x/hooks"; cd "$T/ht" || exit 1
  git init -q -b main
  printf '# hook texts\nhooks/**\n**/hooks/**\n**/hooks.json   # any depth\n' >tools/hook-text-paths.txt
  echo a >hooks/a.ts; echo d >skills/doc.md; echo h >x/hooks/h.ts; echo '{}' >x/hooks.json
  git add -A; git commit -qm base
}
ht_run() { git add -A; git commit -qm change; bash "$root/hook-text-diff.sh" HEAD~1 HEAD tools/hook-text-paths.txt >"$T/ht.out" 2>"$T/ht.err"; echo $?; }
ht_repo; echo more >>skills/doc.md; check "ht: change in a doc outside the list -> 0" 0 "$(ht_run)"
ht_repo; echo more >>hooks/a.ts; check "ht: change in a listed file -> 1" 1 "$(ht_run)"
check "ht: ... the file is named" yes "$(grep -q 'hooks/a.ts' "$T/ht.out" && echo yes || echo no)"
ht_repo; echo more >>x/hooks/h.ts; check "ht: ** matches nested hooks/ -> 1" 1 "$(ht_run)"
ht_repo; echo more >>x/hooks.json; check "ht: **/hooks.json matches at depth -> 1" 1 "$(ht_run)"
ht_repo; echo new >hooks/new.ts; check "ht: added file in a listed dir -> 1" 1 "$(ht_run)"
ht_repo; git rm -q hooks/a.ts; check "ht: deleted listed file -> 1" 1 "$(ht_run)"
ht_repo; sed -i '/^hooks/d' tools/hook-text-paths.txt; echo more >>hooks/a.ts
check "ht: the list is read from the base tree (upstream cannot shorten it) -> 1" 1 "$(ht_run)"
ht_repo; git rm -q tools/hook-text-paths.txt; git commit -qm nolist; echo more >>hooks/a.ts; git add -A; git commit -qm c2
check "ht: no list at the base -> 3" 3 "$(bash "$root/hook-text-diff.sh" HEAD~1 HEAD tools/hook-text-paths.txt >/dev/null 2>&1; echo $?)"
ht_repo; printf '# nothing\n' >tools/hook-text-paths.txt; git add -A; git commit -qm empty; echo more >>hooks/a.ts; git add -A; git commit -qm c3
check "ht: an empty list is an error (2)" 2 "$(bash "$root/hook-text-diff.sh" HEAD~1 HEAD tools/hook-text-paths.txt >/dev/null 2>&1; echo $?)"

# ---------------------------------------------------------------- version-conflict.sh
vc() { printf '%s' "$1" >"$T/plugin.json"; cp "$T/plugin.json" "$T/plugin.orig"; bash "$root/version-conflict.sh" "$T/plugin.json" >/dev/null 2>&1; echo $?; }
VONLY=$'{\n<<<<<<< HEAD\n  "version": "1.0.0-fork.1",\n=======\n  "version": "1.1.0",\n>>>>>>> up\n  "name": "p"\n}\n'
MIXED=$'{\n<<<<<<< HEAD\n  "version": "1.0.0-fork.1",\n  "description": "d"\n=======\n  "version": "1.1.0",\n  "description": "d2"\n>>>>>>> up\n  "name": "p"\n}\n'
TWO=$'{\n<<<<<<< HEAD\n  "version": "1",\n=======\n  "version": "2",\n>>>>>>> up\n  "x": 1,\n<<<<<<< HEAD\n  "a": 1\n=======\n  "a": 2\n>>>>>>> up\n}\n'
check "vc: version-only hunk -> 0" 0 "$(vc "$VONLY")"
check "vc: ... file untouched (read-only)" yes "$(cmp -s "$T/plugin.json" "$T/plugin.orig" && echo yes || echo no)"
check "vc: hunk with another line -> 1" 1 "$(vc "$MIXED")"
check "vc: one version hunk + one other hunk -> 1" 1 "$(vc "$TWO")"
printf 'no markers\n' >"$T/plugin.json"; check "vc: no markers -> 1" 1 "$(bash "$root/version-conflict.sh" "$T/plugin.json" >/dev/null 2>&1; echo $?)"
printf '<<<<<<< a\n"version": "1"\n=======\n"version": "2"\n>>>>>>> b\n' >"$T/readme.txt"; check "vc: not a manifest name -> 1" 1 "$(bash "$root/version-conflict.sh" "$T/readme.txt" >/dev/null 2>&1; echo $?)"

# ---------------------------------------------------------------- sync.sh (gh is a stub)
mkdir -p "$T/stub"
cat >"$T/stub/gh" <<'STUB'
#!/usr/bin/env bash
# gh stub. State lives in $STUB_DIR (prs.json, pr.head, pr.base, merged, am.off); the knobs are
# STUB_* variables: MOVE_HEAD, MOVE_BASE, RETARGET, DRAFT, STATE, ALLOW_AUTO, API_FAIL (read side);
# VIEW_FAIL (state read fails); MERGE_FAIL, MERGE_QUEUE, MERGE_LOST, MERGE_SQUASH, MERGE_MOVE_BASE,
# AFTER_STATE, MERGE_RESET_BASE (merge side).
d=$STUB_DIR
echo "$*" >>"$d/calls.log"
title=""; head=""; base=main
tip() { git --git-dir="$STUB_ORIGIN" rev-parse "refs/heads/$1"; }
push_empty_commit() { # branch message: somebody else pushes to that branch of the origin
  rm -rf "$d/mv"; git clone -q "$STUB_ORIGIN" "$d/mv" && git -C "$d/mv" checkout -q "$1" \
    && git -C "$d/mv" commit -q --allow-empty -m "$2" && git -C "$d/mv" push -q origin "HEAD:refs/heads/$1" \
    || { echo "stub gh: could not move $1" >&2; exit 1; }
}
case "$1 $2" in
  "pr list") cat "$d/prs.json" ;;
  "api repos/"*)
    [ "${STUB_API_FAIL:-0}" != 1 ] || { echo "stub gh: HTTP 403" >&2; exit 1; }
    echo "${STUB_ALLOW_AUTO-false}" ;;
  "pr view")
    br=$(cat "$d/pr.head" 2>/dev/null || true)
    case "$*" in
      *state,baseRefName*)
        [ "${STUB_VIEW_FAIL:-0}" != 1 ] || { echo "stub gh: HTTP 502" >&2; exit 1; }
        [ "${STUB_MOVE_HEAD:-0}" != 1 ] || push_empty_commit "$br" "pushed meanwhile"
        [ "${STUB_MOVE_BASE:-0}" != 1 ] || push_empty_commit main "base moved meanwhile"
        baseref=$(cat "$d/pr.base"); [ "${STUB_RETARGET:-0}" != 1 ] || baseref=develop
        draft=false; [ "${STUB_DRAFT:-0}" != 1 ] || draft=true
        printf '{"state":"%s","baseRefName":"%s","headRefOid":"%s","isDraft":%s,"mergeStateStatus":"CLEAN"}\n' \
          "${STUB_STATE:-OPEN}" "$baseref" "$(tip "$br")" "$draft" ;;
      *mergeCommit*)
        if [ -s "$d/merged" ]; then printf '{"state":"MERGED","mergeCommit":{"oid":"%s"}}\n' "$(cat "$d/merged")"
        else printf '{"state":"%s","mergeCommit":null}\n' "${STUB_AFTER_STATE:-OPEN}"; fi ;;
      *) echo "https://example.invalid/pr/1" ;;
    esac ;;
  "pr merge") # merges like GitHub does: a merge commit, refused when --match-head-commit differs
    [ "${STUB_MERGE_FAIL:-0}" != 1 ] || { echo "stub gh: base branch policy prohibits the merge" >&2; exit 1; }
    case "$*" in *" --merge "*) ;; *) echo "stub gh: merge needs --merge" >&2; exit 1 ;; esac
    br=$(cat "$d/pr.head"); want=""
    while [ $# -gt 0 ]; do case $1 in --match-head-commit) want=$2; shift ;; esac; shift; done
    [ "$(tip "$br")" = "$want" ] || { echo "stub gh: head branch was modified" >&2; exit 1; }
    [ "${STUB_MERGE_QUEUE:-0}" != 1 ] || exit 0   # queued: success exit, nothing merged
    [ "${STUB_MERGE_MOVE_BASE:-0}" != 1 ] || push_empty_commit main "base moved right before the merge"
    rm -rf "$d/mg"
    git clone -q "$STUB_ORIGIN" "$d/mg" && git -C "$d/mg" checkout -q main || { echo "stub gh: clone failed" >&2; exit 1; }
    if [ "${STUB_MERGE_SQUASH:-0}" = 1 ]; then
      git -C "$d/mg" merge -q --squash "origin/$br" && git -C "$d/mg" commit -q -m "squashed #1"
    else
      git -C "$d/mg" merge -q --no-ff -m "Merge pull request #1" "origin/$br"
    fi && git -C "$d/mg" push -q origin HEAD:main || { echo "stub gh: merge failed" >&2; exit 1; }
    git -C "$d/mg" rev-parse HEAD >"$d/merged"
    if [ "${STUB_MERGE_RESET_BASE:-0}" = 1 ]; then
      # the merge commit stays known to the caller's clone (as through a tag) but leaves the branch
      git fetch -q "$d/mg" HEAD && git -C "$d/mg" push -q -f origin HEAD~1:refs/heads/main \
        || { echo "stub gh: could not reset main" >&2; exit 1; }
    fi
    echo '[]' >"$d/prs.json"
    [ "${STUB_MERGE_LOST:-0}" != 1 ] || { echo "stub gh: connection reset after the merge" >&2; exit 1; } ;;
  "pr create" | "pr edit")
    while [ $# -gt 0 ]; do
      case $1 in --title) title=$2; shift ;; --body-file) cp "$2" "$d/body.md"; shift ;; --head) head=$2; shift ;; --base) base=$2; shift ;; esac
      shift
    done
    echo "$title" >"$d/title.txt"
    if [ -n "$head" ]; then
      echo "$head" >"$d/pr.head"; echo "$base" >"$d/pr.base"
      printf '[{"number":1,"headRefName":"%s","isCrossRepository":false}]' "$head" >"$d/prs.json"
    fi
    echo "https://example.invalid/pr/1" ;;
  *) echo "stub gh: unexpected: $*" >&2; exit 1 ;;
esac
STUB
chmod +x "$T/stub/gh"
# git shim: STUB_GIT_FAIL=<text> makes every git call whose arguments contain <text> fail (exit 128);
# STUB_GIT_FAIL_GLOB=<pattern> does the same for a shell glob pattern over the arguments
cat >"$T/stub/git" <<'SHIM'
#!/usr/bin/env bash
if [ -n "${STUB_GIT_FAIL:-}" ]; then
  case "$*" in *"$STUB_GIT_FAIL"*) echo "stub git: injected failure for: $*" >&2; exit 128 ;; esac
fi
if [ -n "${STUB_GIT_FAIL_GLOB:-}" ]; then
  # shellcheck disable=SC2254
  case "$*" in $STUB_GIT_FAIL_GLOB) echo "stub git: injected failure for: $*" >&2; exit 128 ;; esac
fi
exec "$REAL_GIT" "$@"
SHIM
chmod +x "$T/stub/git"
REAL_GIT=$(command -v git); export REAL_GIT
export STUB_DIR="$T/stubdata" STUB_ORIGIN="$T/origin.git"

sy_fresh() {
  rm -rf "$T/up" "$T/origin.git" "$T/fork" "$STUB_DIR"; mkdir -p "$STUB_DIR"; echo '[]' >"$STUB_DIR/prs.json"; : >"$STUB_DIR/calls.log"
  git init -q -b main "$T/up"; cd "$T/up" || exit 1
  mkdir -p plug/hooks plug/.claude-plugin
  echo 'export const a = 1' >plug/hooks/a.ts
  echo 'readme' >README.md
  printf '{\n  "name": "p",\n  "version": "1.0.0",\n  "description": "d"\n}\n' >plug/.claude-plugin/plugin.json
  git add -A; git commit -qm init
  git clone -q --bare "$T/up" "$T/origin.git"
  git clone -q "$T/origin.git" "$T/fork"
  cd "$T/fork" || exit 1
  mkdir -p tools; echo '// fork-patch: keep callit()' >>plug/hooks/a.ts
  sed -i 's/"version": "1.0.0"/"version": "1.0.0-fork.1"/' plug/.claude-plugin/plugin.json
  printf 'plug/hooks/**\n**/hooks.json\n' >tools/hook-text-paths.txt
  cat >tools/fork-guard.sh <<'G'
#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
grep -q 'fork-patch: keep' plug/hooks/a.ts || { echo "fork-guard: marker missing" >&2; exit 1; }
[ "$(grep -rho 'callit(' plug | wc -l)" -eq 1 ] || { echo "fork-guard: callit( must occur exactly once" >&2; exit 1; }
echo "fork-guard: ok"
G
  git add -A; git commit -qm "fork patch"; git push -q origin HEAD:main
}
sy_up() { cd "$T/up" || exit 1; "$@"; git add -A; git commit -qm "upstream change"; }
sy_run() { # prints the decision; the main of the origin is recorded before and after
  cd "$T/fork" || exit 1
  git checkout -q main; git fetch -q origin; git reset -q --hard origin/main; git clean -qfd
  MAIN_BEFORE=$(git -C "$T/origin.git" rev-parse main)
  PATH="$T/stub:$PATH" UPSTREAM_URL="$T/up" PLUGIN_PATHS=plug REPO=x/y "${SYNC_ENV[@]}" bash "$root/sync.sh" >"$T/sync.out" 2>&1
  rc=$?
  MAIN_AFTER=$(git -C "$T/origin.git" rev-parse main)
  printf '%s\n%s\n' "$MAIN_BEFORE" "$MAIN_AFTER" >"$T/main.rec"   # the caller runs us in $(...)
  [ $rc -eq 0 ] || { echo "rc$rc"; return; }
  sed -n 's/^DECISION=//p' "$T/sync.out"
}
SYNC_ENV=(env)
main_same() { check "$1: main of the origin unchanged" "$(sed -n 1p "$T/main.rec")" "$(sed -n 2p "$T/main.rec")"; }
body_has() { grep -q -F -- "$1" "$STUB_DIR/body.md" && echo yes || echo no; }
branches() { git -C "$T/origin.git" for-each-ref --format='%(refname:short)' 'refs/heads/upstream-sync/*'; }
title() { cat "$STUB_DIR/title.txt"; }

sy_fresh; check "sync: nothing new -> nothing" nothing "$(sy_run)"; main_same "sync: nothing new"
check "sync: ... no branch, no pr call" 00 "$(branches | wc -l)$(grep -c 'pr create' "$STUB_DIR/calls.log")"

# a harmless commit becomes a PR, not a merge
sy_fresh; sy_up sh -c 'echo more >>README.md'
check "sync: harmless README commit -> pr-created (no auto-merge)" pr-created "$(sy_run)"; main_same "sync: harmless commit"
check "sync: ... one upstream-sync branch exists" 1 "$(branches | wc -l)"
check "sync: ... the branch contains the upstream commit" yes "$(git -C "$T/origin.git" merge-base --is-ancestor "$(git -C "$T/up" rev-parse HEAD)" "$(branches | head -n1)" && echo yes || echo no)"
check "sync: ... the branch is named upstream-sync/<date>" "upstream-sync/$(date -u +%F)" "$(branches)"
check "sync: ... pr targets main" yes "$(grep -q -- '--base main' "$STUB_DIR/calls.log" && echo yes || echo no)"
check "sync: ... title is plain" "sync: upstream $(git -C "$T/up" rev-parse --short=12 HEAD)" "$(title)"
check "sync: ... body: no hits" yes "$(body_has '| Guardrail hits | 0 |')"
check "sync: ... body lists the upstream commit" yes "$(body_has 'upstream change')"
check "sync: ... body lists the changed file" yes "$(body_has 'README.md')"
check "sync: ... body: fork-guard passed" yes "$(body_has 'fork-guard on the merged tree | passed')"

# guardrail hits show up in the text
sy_fresh; sy_up sh -c 'mkdir -p plug/lib; echo "fetch(\"https://example.com\")" >plug/lib/n.ts'
check "sync: new fetch( -> pr-created" pr-created "$(sy_run)"; main_same "sync: fetch("
check "sync: ... body shows the pattern hit" yes "$(body_has 'plug/lib/n.ts')"
check "sync: ... hit counted" yes "$(body_has '| Guardrail hits | 1 |')"
check "sync: ... not a hook text change" no "$(grep -q 'hook texts changed' "$STUB_DIR/title.txt" && echo yes || echo no)"

# the hook-text rule: a change to a listed file is flagged, a change to an unlisted file is not
sy_fresh; sy_up sh -c 'sed -i "1s/.*/export const a = 2/" plug/hooks/a.ts'
check "sync: listed hook file changed -> pr-created" pr-created "$(sy_run)"; main_same "sync: hook text"
check "sync: ... title says so" "sync: upstream $(git -C "$T/up" rev-parse --short=12 HEAD) [hook texts changed]" "$(title)"
check "sync: ... body names the file" yes "$(body_has 'Hook text changed: `plug/hooks/a.ts`')"
check "sync: ... summary row" yes "$(body_has '| Hook texts changed | YES |')"
sy_fresh; sy_up sh -c 'mkdir -p plug/lib; echo "export const c = 1" >plug/lib/c.ts'
check "sync: unlisted file changed -> pr-created" pr-created "$(sy_run)"; main_same "sync: unlisted file"
check "sync: ... no hook text marker" no "$(grep -q 'hook texts changed' "$STUB_DIR/title.txt" && echo yes || echo no)"
check "sync: ... summary row says no" yes "$(body_has '| Hook texts changed | no |')"

# fork-guard result on the merged tree
sy_fresh; sy_up sh -c 'mkdir -p plug/lib; echo "callit()" >plug/lib/c.ts'
check "sync: clean merge that breaks the patch -> pr-created" pr-created "$(sy_run)"; main_same "sync: guard"
check "sync: ... title flags fork-guard" "sync: upstream $(git -C "$T/up" rev-parse --short=12 HEAD) [fork-guard failed]" "$(title)"
check "sync: ... body has the guard message" yes "$(body_has 'callit( must occur exactly once')"

# conflicts, with version conflicts labelled
sy_fresh; sy_up sh -c 'sed -i "s/\"version\": \"1.0.0\"/\"version\": \"1.1.0\"/" plug/.claude-plugin/plugin.json'
check "sync: version-only manifest conflict -> pr-created" pr-created "$(sy_run)"; main_same "sync: version conflict"
check "sync: ... labelled as version lines only" yes "$(body_has 'plugin.json` (version lines only)')"
sy_fresh; sy_up sh -c 'sed -i "s/\"version\": \"1.0.0\"/\"version\": \"1.1.0\"/; s/\"description\": \"d\"/\"description\": \"d2\"/" plug/.claude-plugin/plugin.json'
check "sync: manifest conflict beyond the version line -> pr-created" pr-created "$(sy_run)"
check "sync: ... labelled as not only version lines" yes "$(body_has 'not only version lines')"
sy_fresh; sy_up sh -c 'echo line >>plug/hooks/a.ts'
check "sync: conflict in code -> pr-created" pr-created "$(sy_run)"; main_same "sync: code conflict"
check "sync: ... listed as merge conflict" yes "$(body_has 'Merge conflict')"

# workflow files are withheld
sy_fresh; sy_up sh -c 'mkdir -p .github/workflows; echo "on: push" >.github/workflows/up.yml'
check "sync: upstream workflow -> pr-created" pr-created "$(sy_run)"; main_same "sync: workflow"
check "sync: ... body names it" yes "$(body_has '.github/workflows/up.yml')"
check "sync: ... the file is not on the pushed branch" no "$(git -C "$T/origin.git" ls-tree -r --name-only "$(branches | head -n1)" | grep -q '^.github/workflows/up.yml$' && echo yes || echo no)"

# the open pull request is updated, not duplicated
sy_fresh; sy_up sh -c 'echo one >>README.md'
check "pr: first run creates" pr-created "$(sy_run)"; b1=$(branches); sha1=$(git -C "$T/origin.git" rev-parse "$b1")
check "pr: same state again -> pr-unchanged" pr-unchanged "$(sy_run)"; main_same "pr: unchanged"
check "pr: ... branch not rewritten" "$sha1" "$(git -C "$T/origin.git" rev-parse "$b1")"
sy_up sh -c 'echo two >>README.md'
check "pr: newer upstream -> pr-updated" pr-updated "$(sy_run)"; main_same "pr: updated"
check "pr: ... still one branch, same name" "$b1" "$(branches)"
check "pr: ... branch moved" yes "$([ "$sha1" != "$(git -C "$T/origin.git" rev-parse "$b1")" ] && echo yes || echo no)"
check "pr: ... branch has the newer upstream commit" yes "$(git -C "$T/origin.git" merge-base --is-ancestor "$(git -C "$T/up" rev-parse HEAD)" "$b1" && echo yes || echo no)"
check "pr: ... body was edited, no second create" 1 "$(grep -c 'pr create' "$STUB_DIR/calls.log")"
check "pr: ... edit call happened" 1 "$(grep -c 'pr edit' "$STUB_DIR/calls.log")"
# a person pushed to the sync branch: the sync leaves it alone
cd "$T" && rm -rf human && git clone -q "$T/origin.git" human && cd human && git checkout -q "$b1" \
  && GIT_AUTHOR_EMAIL=h@example.invalid GIT_COMMITTER_EMAIL=h@example.invalid git commit -q --allow-empty -m "human fix" && git push -q origin "HEAD:refs/heads/$b1"
humansha=$(git -C "$T/origin.git" rev-parse "$b1")
sy_up sh -c 'echo three >>README.md'
check "pr: person's commit on the branch -> pr-human-edits" pr-human-edits "$(sy_run)"; main_same "pr: human edits"
check "pr: ... branch untouched" "$humansha" "$(git -C "$T/origin.git" rev-parse "$b1")"

# upstream default branch is resolved when none is given; other base branch is honoured
sy_fresh; cd "$T/up" && git branch -q -m trunk && echo more >>README.md && git add -A && git commit -qm c
check "sync: upstream default branch 'trunk' is found" pr-created "$(sy_run)"
sy_fresh; sy_up sh -c 'echo more >>README.md'
cd "$T/fork" && git checkout -q -b sync-test/base && git push -q origin HEAD:refs/heads/sync-test/base && git checkout -q main
SYNC_ENV=(env BASE=sync-test/base)
cd "$T/fork" && git checkout -q sync-test/base
MAIN_BEFORE=$(git -C "$T/origin.git" rev-parse main)
PATH="$T/stub:$PATH" UPSTREAM_URL="$T/up" PLUGIN_PATHS=plug REPO=x/y BASE=sync-test/base bash "$root/sync.sh" >"$T/sync.out" 2>&1
MAIN_AFTER=$(git -C "$T/origin.git" rev-parse main)
printf '%s\n%s\n' "$MAIN_BEFORE" "$MAIN_AFTER" >"$T/main.rec"
check "sync: BASE=<test branch> targets that branch" yes "$(grep -q -- '--base sync-test/base' "$STUB_DIR/calls.log" && echo yes || echo no)"; main_same "sync: test base"
SYNC_ENV=(env)

# ---------------------------------------------------------------- auto-merge (opt-in)
merges() { grep -c 'pr merge' "$STUB_DIR/calls.log" || true; }
am_blocked() { # label letter: the pull request stays open, nothing reached the origin's main
  main_same "$1"
  check "$1: no merge call" 0 "$(merges)"
  check "$1: title says blocked" yes "$(grep -q -F '[auto-merge blocked]' "$STUB_DIR/title.txt" && echo yes || echo no)"
  check "$1: body names blocker $2" yes "$(body_has "**$2**")"
}
SYNC_ENV=(env AUTO_MERGE=1)

# success: a merge commit with the pushed head, upstream SHAs preserved
sy_fresh; sy_up sh -c 'echo more >>README.md'
check "am: clean sync -> merged" merged "$(sy_run)"
pushed=$(git -C "$T/origin.git" rev-parse "$(branches)")
check "am: ... exactly one merge call" 1 "$(merges)"
check "am: ... with --merge and --match-head-commit <pushed sha>" "pr merge 1 -R x/y --merge --match-head-commit $pushed" "$(grep 'pr merge' "$STUB_DIR/calls.log")"
check "am: ... no squash, rebase or admin" 0 "$(grep -c -e '--squash' -e '--rebase' -e '--admin' "$STUB_DIR/calls.log" || true)"
check "am: ... origin main moved" yes "$([ "$(sed -n 1p "$T/main.rec")" != "$(sed -n 2p "$T/main.rec")" ] && echo yes || echo no)"
check "am: ... main contains the upstream commit" yes "$(git -C "$T/origin.git" merge-base --is-ancestor "$(git -C "$T/up" rev-parse HEAD)" main && echo yes || echo no)"
check "am: ... main's tip is a merge commit" 2 "$(git -C "$T/origin.git" rev-list --parents -n1 main | wc -w | awk '{print $1 - 1}')"
check "am: ... title has no blocked marker" no "$(grep -q 'auto-merge blocked' "$STUB_DIR/title.txt" && echo yes || echo no)"
check "am: ... body: no blockers" yes "$(body_has '| Auto-merge blockers | 0 |')"

# hook-text and capability findings stay in the text and do not block
sy_fresh; sy_up sh -c 'echo "export const b = 1" >plug/hooks/b.ts; mkdir -p plug/lib; echo "fetch(\"https://example.com\")" >plug/lib/n.ts'
check "am: hook text change plus fetch( do not block -> merged" merged "$(sy_run)"
check "am: ... findings in the body" yesyes "$(body_has 'Hook text added: `plug/hooks/b.ts`')$(body_has 'plug/lib/n.ts')"

# (a) conflict, also when only the version lines conflict
sy_fresh; sy_up sh -c 'echo line >>plug/hooks/a.ts'
check "am a: code conflict -> pr-blocked" pr-blocked "$(sy_run)"; am_blocked "am a: code conflict" a
sy_fresh; sy_up sh -c 'sed -i "s/\"version\": \"1.0.0\"/\"version\": \"1.1.0\"/" plug/.claude-plugin/plugin.json'
check "am a: version-only conflict -> pr-blocked" pr-blocked "$(sy_run)"; am_blocked "am a: version-only conflict" a

# (b) fork-guard failed, and fork-guard missing
sy_fresh; sy_up sh -c 'mkdir -p plug/lib; echo "callit()" >plug/lib/c.ts'
check "am b: failing fork-guard -> pr-blocked" pr-blocked "$(sy_run)"; am_blocked "am b: guard failed" b
sy_fresh; sy_up sh -c 'echo more >>README.md'
cd "$T/fork" && git rm -q tools/fork-guard.sh && git commit -qm "no guard" && git push -q origin HEAD:main
check "am b: no tools/fork-guard.sh -> pr-blocked" pr-blocked "$(sy_run)"; am_blocked "am b: guard missing" b

# (c) a changed manifest that is not valid JSON, inside plugin_paths or below .claude-plugin/
sy_fresh; sy_up sh -c 'echo "{broken" >plug/hooks/hooks.json'
check "am c: invalid hooks.json in plugin_paths -> pr-blocked" pr-blocked "$(sy_run)"; am_blocked "am c: invalid hooks.json" c
sy_fresh; sy_up sh -c 'mkdir -p other/.claude-plugin; echo "{broken" >other/.claude-plugin/marketplace.json'
check "am c: invalid manifest below .claude-plugin/ -> pr-blocked" pr-blocked "$(sy_run)"; am_blocked "am c: invalid marketplace.json" c
sy_fresh; sy_up sh -c 'echo "{\"hooks\":{}}" >plug/hooks/hooks.json'
check "am c: valid new hooks.json -> merged" merged "$(sy_run)"
sy_fresh; sy_up sh -c 'mkdir -p other; echo "{broken" >other/package.json'
check "am c: invalid package.json outside plugin_paths -> merged" merged "$(sy_run)"

# (d) upstream changed workflow files
sy_fresh; sy_up sh -c 'mkdir -p .github/workflows; echo "on: push" >.github/workflows/up.yml'
check "am d: workflow change -> pr-blocked" pr-blocked "$(sy_run)"; am_blocked "am d: workflow" d

# (e) a person's commit on the sync branch: left alone, never merged
sy_fresh; sy_up sh -c 'echo one >>README.md'
SYNC_ENV=(env); check "am e: setup, plain run creates the pr" pr-created "$(sy_run)"; b1=$(branches)
cd "$T" && rm -rf human && git clone -q "$T/origin.git" human && cd human && git checkout -q "$b1" \
  && GIT_AUTHOR_EMAIL=h@example.invalid GIT_COMMITTER_EMAIL=h@example.invalid git commit -q --allow-empty -m "human fix" && git push -q origin "HEAD:refs/heads/$b1"
humansha=$(git -C "$T/origin.git" rev-parse "$b1")
sy_up sh -c 'echo two >>README.md'
SYNC_ENV=(env AUTO_MERGE=1)
check "am e: person's commit -> pr-human-edits" pr-human-edits "$(sy_run)"
main_same "am e"; check "am e: no merge call" 0 "$(merges)"
check "am e: branch untouched" "$humansha" "$(git -C "$T/origin.git" rev-parse "$b1")"

# (f) the head of the pull request is not the pushed commit
SYNC_ENV=(env AUTO_MERGE=1 STUB_MOVE_HEAD=1)
sy_fresh; sy_up sh -c 'echo more >>README.md'
check "am f: moved head -> pr-blocked" pr-blocked "$(sy_run)"; am_blocked "am f: head moved" f
check "am f: ... body says it was found after the push" yes "$(body_has 'Auto-merge blocked after the push')"
SYNC_ENV=(env AUTO_MERGE=1)

# a refused merge fails the run and tries nothing else
SYNC_ENV=(env AUTO_MERGE=1 STUB_MERGE_FAIL=1)
sy_fresh; sy_up sh -c 'echo more >>README.md'
check "am: refused merge (branch protection) -> run fails (rc1)" rc1 "$(sy_run)"; main_same "am: refused merge"
check "am: ... one merge attempt only" 1 "$(merges)"
check "am: ... clear message" yes "$(grep -q 'gh pr merge failed' "$T/sync.out" && echo yes || echo no)"
check "am: ... decision merge-failed" merge-failed "$(sed -n 's/^DECISION=//p' "$T/sync.out")"
SYNC_ENV=(env AUTO_MERGE=1)

# update path and unchanged path of an open pull request
sy_fresh; sy_up sh -c 'echo one >>README.md'
SYNC_ENV=(env); check "am: open pr created without auto-merge" pr-created "$(sy_run)"
SYNC_ENV=(env AUTO_MERGE=1); check "am: same state, auto-merge on -> pr-unchanged (not pushed by this run)" pr-unchanged "$(sy_run)"
main_same "am: pr-unchanged"; check "am: ... no merge call" 0 "$(merges)"
sy_up sh -c 'echo two >>README.md'
check "am: newer upstream, open pr -> merged" merged "$(sy_run)"; check "am: ... one merge call" 1 "$(merges)"

# off by default and when set to false
for v in 0 false ""; do
  SYNC_ENV=(env "AUTO_MERGE=$v"); sy_fresh; sy_up sh -c 'echo more >>README.md'
  check "am off ('$v'): pr-created" pr-created "$(sy_run)"; main_same "am off ('$v')"
  check "am off ('$v'): no merge call" 0 "$(merges)"
done
SYNC_ENV=(env AUTO_MERGE=yes); sy_fresh; sy_up sh -c 'echo more >>README.md'
check "am: AUTO_MERGE=yes is refused (rc1)" rc1 "$(sy_run)"; check "am: ... nothing pushed" 0 "$(branches | wc -l)"
check "am: ... says why" yes "$(grep -q 'AUTO_MERGE must be' "$T/sync.out" && echo yes || echo no)"
SYNC_ENV=(env AUTO_MERGE=1 DRY_RUN=1); sy_fresh; sy_up sh -c 'echo more >>README.md'
check "am: DRY_RUN decision" pr-created "$(sy_run)"; main_same "am: dry run"
check "am: ... says it would auto-merge, calls nothing" yes "$(grep -q 'would auto-merge' "$T/sync.out" && [ ! -s "$STUB_DIR/calls.log" ] && echo yes || echo no)"
SYNC_ENV=(env)

# structure: the only way onto the base branch is one gh pr merge with --merge and --match-head-commit
code=$(grep -v '^[[:space:]]*#' "$root/sync.sh")
check "am: exactly one merging gh pr merge in sync.sh code" 1 "$(grep -c 'gh pr merge "\$pr_num" -R "\$repo" --merge' <<<"$code")"
check "am: ... and no other gh pr merge (no native auto-merge handling)" 1 "$(grep -c 'gh pr merge "\$pr_num"' <<<"$code")"
check "am: no leading + in the push refspec (it overrides the lease)" 0 "$(grep -c 'git push.*"+refs' <<<"$code" || true)"
check "am: ... it passes --merge --match-head-commit" 1 "$(grep -c 'gh pr merge .* --merge --match-head-commit "\$pushed"' <<<"$code")"
check "am: ... no squash, rebase, admin or auto in sync.sh code" 0 "$(grep -c -e '--squash' -e '--rebase' -e '--admin' -e '--auto' <<<"$code" || true)"

# ---------------------------------------------------------------- review round 1: fail-closed, bound to the checked state
sy_human_commit() { # branch author-email committer-email: a commit on the sync branch by somebody else
  cd "$T" && rm -rf human && git clone -q "$T/origin.git" human && cd human && git checkout -q "$1" \
    && GIT_AUTHOR_EMAIL=$2 GIT_COMMITTER_EMAIL=$3 git commit -q --allow-empty -m "manual change" && git push -q origin "HEAD:refs/heads/$1"
}
sy_write() { printf '%s' "$1" >"$2"; }
open_pr() { # a sync pull request created without auto-merge (state of an earlier run)
  SYNC_ENV=(env); check "setup: open sync pull request" pr-created "$(sy_run)"; b1=$(branches)
  SYNC_ENV=(env AUTO_MERGE=1)
}

# E: the push never overwrites a branch it did not read, and never targets the base branch
pf=$(sed -n '/^push_sync_branch()/,/^}/p' "$root/sync.sh")
rm -rf "$T/lease"; mkdir -p "$T/lease"; cd "$T/lease" || exit 1
git init -q --bare o.git; git init -q -b main w; cd w || exit 1
git commit -q --allow-empty -m a; git remote add origin ../o.git
git push -q origin refs/heads/main:refs/heads/upstream-sync/x; held=$(git rev-parse HEAD)
git commit -q --allow-empty -m b; mine=$(git rev-parse HEAD)
rewritten=$(git commit-tree "$(git rev-parse 'HEAD^{tree}')" -m rewritten)
run_push() { bash -c "die() { echo \"\$*\" >&2; exit 9; }; base_branch=main; $pf; push_sync_branch upstream-sync/x '$1'" >/dev/null 2>&1; echo $?; }
git update-ref refs/heads/upstream-sync/x "$rewritten"
check "push: remote branch that must not exist but does -> refused (no overwrite)" 1 "$(run_push '')"
check "push: ... remote tip unchanged" "$held" "$(git --git-dir=../o.git rev-parse refs/heads/upstream-sync/x)"
check "push: stale expected sha -> refused" 1 "$(run_push "$mine")"
check "push: ... remote tip unchanged" "$held" "$(git --git-dir=../o.git rev-parse refs/heads/upstream-sync/x)"
check "push: the sha that was read -> allowed (rewrite of that branch)" 0 "$(run_push "$held")"
check "push: ... remote tip is ours" "$rewritten" "$(git --git-dir=../o.git rev-parse refs/heads/upstream-sync/x)"
check "push: the base branch is refused even below upstream-sync/" 9 "$(bash -c "die() { echo \"\$*\" >&2; exit 9; }; base_branch=upstream-sync/b; $pf; push_sync_branch upstream-sync/b ''" >/dev/null 2>&1; echo $?)"

# E: the daily branch and its suffixed twin both exist (closed PRs): a third name, nothing overwritten
sy_fresh; sy_up sh -c 'echo more >>README.md'
today="upstream-sync/$(date -u +%F)"; sh1="$today-$(git -C "$T/up" rev-parse --short=12 HEAD)"
cd "$T" && rm -rf seed && git clone -q "$T/origin.git" seed && cd seed \
  && git checkout -q -b "$today" && git commit -q --allow-empty -m "kept 1" && git push -q origin "HEAD:refs/heads/$today" \
  && git checkout -q -b "$sh1" && git commit -q --allow-empty -m "kept 2" && git push -q origin "HEAD:refs/heads/$sh1"
k1=$(git -C "$T/origin.git" rev-parse "$today"); k2=$(git -C "$T/origin.git" rev-parse "$sh1")
SYNC_ENV=(env)
check "sync: both branch names taken -> pr-created on a third name" pr-created "$(sy_run)"; main_same "sync: names taken"
check "sync: ... first branch untouched" "$k1" "$(git -C "$T/origin.git" rev-parse "$today")"
check "sync: ... second branch untouched" "$k2" "$(git -C "$T/origin.git" rev-parse "$sh1")"
check "sync: ... three sync branches now" 3 "$(branches | wc -l)"

# E: a pull request from another repository is not our sync pull request
sy_fresh; sy_up sh -c 'echo more >>README.md'
echo '[{"number":7,"headRefName":"upstream-sync/theirs","isCrossRepository":true}]' >"$STUB_DIR/prs.json"
check "sync: cross-repository PR with a sync-looking head is ignored -> pr-created" pr-created "$(sy_run)"
check "sync: ... a new pull request was created, none edited" 10 "$(grep -c 'pr create' "$STUB_DIR/calls.log")$(grep -c 'pr edit' "$STUB_DIR/calls.log" || true)"

# F: who made a commit on the sync branch is bound to committer AND author, not to an address in %ae
sy_fresh; sy_up sh -c 'echo one >>README.md'; open_pr
sy_human_commit "$b1" 41898282+github-actions[bot]@users.noreply.github.com person@example.invalid; keep=$(git -C "$T/origin.git" rev-parse "$b1")
sy_up sh -c 'echo two >>README.md'
check "am F: bot-authored commit committed by a person (cherry-pick) -> pr-human-edits" pr-human-edits "$(sy_run)"
main_same "am F: cherry-pick"; check "am F: ... no merge call" 0 "$(merges)"
check "am F: ... branch untouched" "$keep" "$(git -C "$T/origin.git" rev-parse "$b1")"
sy_fresh; sy_up sh -c 'echo one >>README.md'; open_pr
cd "$T" && rm -rf human && git clone -q "$T/origin.git" human && cd human && git checkout -q "$b1" \
  && GIT_COMMITTER_EMAIL=person@example.invalid git commit -q --amend --no-edit && git push -q --force origin "HEAD:refs/heads/$b1"
keep=$(git -C "$T/origin.git" rev-parse "$b1")
sy_up sh -c 'echo two >>README.md'
check "am F: tip amended by a person -> pr-human-edits" pr-human-edits "$(sy_run)"
main_same "am F: amend"; check "am F: ... branch untouched" "$keep" "$(git -C "$T/origin.git" rev-parse "$b1")"
# a fast-forward to an upstream commit by a person is not a person's edit of the branch
sy_fresh; cd "$T/up" && git fetch -q "$T/origin.git" main && git merge -q --ff-only FETCH_HEAD
sy_up sh -c 'echo one >>README.md'
SYNC_ENV=(env); check "am F: setup, ff sync creates the pr" pr-created "$(sy_run)"
check "am F: ... the branch is a fast-forward to upstream" "$(git -C "$T/up" rev-parse HEAD)" "$(git -C "$T/origin.git" rev-parse "$(branches)")"
sy_up sh -c 'echo two >>README.md'
SYNC_ENV=(env); check "am F: next upstream commit -> pr-updated (not pr-human-edits)" pr-updated "$(sy_run)"; SYNC_ENV=(env AUTO_MERGE=1)
# A: a commit listing that fails is a failed check, not "no commits by a person"
sy_fresh; sy_up sh -c 'echo one >>README.md'; open_pr
sy_up sh -c 'echo two >>README.md'; before=$(git -C "$T/origin.git" rev-parse "$b1")
SYNC_ENV=(env AUTO_MERGE=1 'STUB_GIT_FAIL=log --format=%H %ae %ce')
check "am A: commit listing fails -> run fails (rc1)" rc1 "$(sy_run)"; main_same "am A: log fails"
check "am A: ... says check failed" yes "$(grep -q 'check failed: cannot read the commits' "$T/sync.out" && echo yes || echo no)"
check "am A: ... branch untouched, no merge" "$before/0" "$(git -C "$T/origin.git" rev-parse "$b1")/$(merges)"
SYNC_ENV=(env AUTO_MERGE=1)

# A + C: manifest checks fail closed and demand exactly one JSON value
SYNC_ENV=(env AUTO_MERGE=1 'STUB_GIT_FAIL=--diff-filter=d')
sy_fresh; sy_up sh -c 'echo "{}" >plug/hooks/hooks.json'
check "am A: listing the changed files fails -> pr-blocked" pr-blocked "$(sy_run)"; am_blocked "am A: manifest listing fails" c
check "am A: ... says check failed" yes "$(body_has 'check failed: cannot list the files changed by the merge')"
SYNC_ENV=(env AUTO_MERGE=1 'STUB_GIT_FAIL=show HEAD:')
sy_fresh; sy_up sh -c 'echo "{}" >plug/hooks/hooks.json'
check "am A: reading a manifest fails -> pr-blocked" pr-blocked "$(sy_run)"; am_blocked "am A: manifest read fails" c
check "am A: ... says check failed" yes "$(body_has 'check failed: cannot read plug/hooks/hooks.json')"
SYNC_ENV=(env AUTO_MERGE=1)
i=0
for content in '' '   ' '{} {}' '{"a":1} [2]' '{"a":'; do
  i=$((i + 1)); sy_fresh; sy_up sy_write "$content" plug/hooks/hooks.json
  check "am C: manifest content #$i is not exactly one JSON value -> pr-blocked" pr-blocked "$(sy_run)"; am_blocked "am C #$i" c
done
sy_fresh; sy_up sh -c 'echo "[1, 2]" >plug/hooks/hooks.json'
check "am C: one JSON value (an array) is accepted -> merged" merged "$(sy_run)"

# D: plugin_paths mean the same to the manifest check and to the capability scan
ok_norm() { check "paths: '$1' -> '$2'" "$2" "$(normalize_plugin_path "$1" || echo REFUSED)"; }
# shellcheck source=../paths.sh
. "$root/paths.sh"
ok_norm plug plug; ok_norm plug/ plug; ok_norm plug/. plug; ok_norm ./plug plug; ok_norm ./a//b/ a/b; ok_norm . .; ok_norm ./ .
ok_norm /etc REFUSED; ok_norm ../x REFUSED; ok_norm a/../b REFUSED; ok_norm '' REFUSED; ok_norm ':(exclude)x' REFUSED; ok_norm 'pl*' REFUSED
ok_norm 'a..b' 'a..b'; ok_norm './:(top)x' REFUSED; ok_norm './:x' REFUSED; ok_norm './/:x' REFUSED
SYNC_ENV=(env AUTO_MERGE=1 PLUGIN_PATHS=plug/.)
sy_fresh; sy_up sh -c 'echo "{broken" >plug/hooks/hooks.json'
check "am D: plugin_paths 'plug/.' still covers plug/hooks/hooks.json -> pr-blocked" pr-blocked "$(sy_run)"; am_blocked "am D: plug/." c
SYNC_ENV=(env AUTO_MERGE=1 PLUGIN_PATHS=./plug//)
sy_fresh; sy_up sh -c 'echo "{broken" >plug/hooks/hooks.json'
check "am D: plugin_paths './plug//' -> pr-blocked" pr-blocked "$(sy_run)"; am_blocked "am D: ./plug//" c
for bad in ../plug /abs plug/../x; do
  SYNC_ENV=(env AUTO_MERGE=1 "PLUGIN_PATHS=$bad"); sy_fresh; sy_up sh -c 'echo more >>README.md'
  check "am D: plugin_paths '$bad' fails the run (rc1)" rc1 "$(sy_run)"; check "am D: ... nothing pushed" 0 "$(branches | wc -l)"
done
SYNC_ENV=(env AUTO_MERGE=1)

# G: the guard runs the way its shebang says, and a merge that deletes it does not pass
sy_fresh
cd "$T/fork" && cat >tools/fork-guard.sh <<'G'
#!/usr/bin/env bash
set -eu
cd "$(dirname "$0")/.."
if [[ -e plug/lib/c.ts ]]; then echo "fork-guard: c.ts must not exist" >&2; exit 1; fi
echo "fork-guard: ok"
G
git add -A && git commit -qm "bash guard" && git push -q origin HEAD:main
sy_up sh -c 'mkdir -p plug/lib; echo "x" >plug/lib/c.ts'
check "am G: a bash guard that fails under bash -> pr-blocked" pr-blocked "$(sy_run)"; am_blocked "am G: bash guard" b
check "am G: ... the guard message is in the body" yes "$(body_has 'c.ts must not exist')"
sy_fresh; cd "$T/up" && git fetch -q "$T/origin.git" main && git merge -q --ff-only FETCH_HEAD
sy_up git rm -q tools/fork-guard.sh
check "am G: upstream deletes tools/fork-guard.sh -> pr-blocked" pr-blocked "$(sy_run)"; am_blocked "am G: guard deleted" b
check "am G: ... body says the merge removes it" yes "$(body_has 'The merge removes `tools/fork-guard.sh`')"

# G: a guard that is a directory, a symlink or a submodule is not a guard
for kind in dir symlink; do
  sy_fresh; cd "$T/up" && git fetch -q "$T/origin.git" main && git merge -q --ff-only FETCH_HEAD
  if [ "$kind" = dir ]; then sy_up sh -c 'git rm -q tools/fork-guard.sh; mkdir tools/fork-guard.sh; echo x >tools/fork-guard.sh/x'
  else sy_up sh -c 'git rm -q tools/fork-guard.sh; ln -s nowhere tools/fork-guard.sh'; fi
  check "am G: the merge turns the guard into a $kind -> pr-blocked" pr-blocked "$(sy_run)"; am_blocked "am G: guard is a $kind" b
  check "am G: ... body says so" yes "$(body_has 'something other than a regular file')"
done
sy_fresh; cd "$T/fork" && git rm -q tools/fork-guard.sh && ln -s nowhere tools/fork-guard.sh && git add -A && git commit -qm "guard as symlink" && git push -q origin HEAD:main
sy_up sh -c 'echo more >>README.md'
check "am G: the pre-merge guard is a symlink -> pr-blocked" pr-blocked "$(sy_run)"; am_blocked "am G: pre-merge guard symlink" b
check "am G: ... body says so" yes "$(body_has 'is not a regular file')"

# G: a merge that changes the guard at all is blocked, the guard that ran is the one from the base
guard_ff() { sy_fresh; cd "$T/up" && git fetch -q "$T/origin.git" main && git merge -q --ff-only FETCH_HEAD; }
guard_ff; sy_up sh -c 'echo "# upstream edit" >>tools/fork-guard.sh'
check "am G: upstream edits the guard (content) -> pr-blocked" pr-blocked "$(sy_run)"; am_blocked "am G: guard content" b
check "am G: ... body says the guard was changed" yes "$(body_has 'fork-guard changed by upstream')"
guard_ff; sy_up chmod +x tools/fork-guard.sh
check "am G: upstream changes the guard's mode -> pr-blocked" pr-blocked "$(sy_run)"; am_blocked "am G: guard mode" b
check "am G: ... body says the guard was changed" yes "$(body_has 'fork-guard changed by upstream')"
guard_ff; sy_up sh -c 'echo more >>README.md'
check "am G: upstream leaves the guard alone -> merged" merged "$(sy_run)"
guard_ff; sy_up sh -c 'echo "# upstream edit" >>tools/fork-guard.sh'
SYNC_ENV=(env); check "sync: guard change without auto-merge -> pr-created" pr-created "$(sy_run)"
check "sync: ... body notes the changed guard" yes "$(body_has 'Upstream changed `tools/fork-guard.sh`')"
SYNC_ENV=(env AUTO_MERGE=1)
guard_ff; sy_up sh -c 'echo "# upstream edit" >>tools/fork-guard.sh'
SYNC_ENV=(env AUTO_MERGE=1 'STUB_GIT_FAIL=diff --quiet --no-renames'); check "am G: comparing the guard fails -> run fails (rc1)" rc1 "$(sy_run)"; main_same "am G: compare fails"
check "am G: ... says check failed, nothing written" yes "$(grep -q 'check failed: cannot compare tools/fork-guard.sh' "$T/sync.out" && [ "$(branches | wc -l)" -eq 0 ] && echo yes || echo no)"
SYNC_ENV=(env AUTO_MERGE=1)

# G: the guard runs without a way to write: no token in its environment, no .git in its tree
guard_with() { # label script-body: a fork guard that fails with a message when its sandbox leaks
  sy_fresh; cd "$T/fork" || exit 1
  printf '#!/bin/sh\nset -eu\ncd "$(dirname "$0")/.."\n%s\necho "fork-guard: ok"\n' "$2" >tools/fork-guard.sh
  git add -A; git commit -qm "sandbox probe guard"; git push -q origin HEAD:main
  sy_up sh -c 'echo more >>README.md'
}
SYNC_ENV=(env AUTO_MERGE=1 GH_TOKEN=probe-gh GITHUB_TOKEN=probe-github ACTIONS_RUNTIME_TOKEN=probe-rt)
guard_with env '[ -z "${GH_TOKEN:-}${GITHUB_TOKEN:-}${ACTIONS_RUNTIME_TOKEN:-}" ] || { echo "guard sees a token" >&2; exit 1; }'
check "am G: the guard does not see GH_TOKEN, GITHUB_TOKEN or ACTIONS_*" merged "$(sy_run)"
guard_with env '[ "$(env | grep -c "probe-")" -eq 0 ] || { echo "guard sees a token" >&2; exit 1; }
[ "$(printenv | wc -l)" -lt 12 ] || { echo "guard sees a large environment" >&2; exit 1; }'
check "am G: ... and only a small environment" merged "$(sy_run)"
guard_with tree '[ ! -e .git ] || { echo "guard sees .git" >&2; exit 1; }
[ -e plug/hooks/a.ts ] || { echo "guard sees no merged tree" >&2; exit 1; }
grep -q "^more" README.md || { echo "guard does not see the merged README" >&2; exit 1; }'
check "am G: the guard runs in the merged tree without .git" merged "$(sy_run)"
SYNC_ENV=(env AUTO_MERGE=1)

# B: the merge is bound to the state that was checked, and only a read-back MERGED counts
bound() { # label env-assignment
  SYNC_ENV=(env AUTO_MERGE=1 "$2"); sy_fresh; sy_up sh -c 'echo more >>README.md'
  check "am B: $1 -> pr-blocked" pr-blocked "$(sy_run)"
  check "am B: $1: no merge call" 0 "$(merges)"
  check "am B: $1: title says blocked" yes "$(grep -q -F '[auto-merge blocked]' "$STUB_DIR/title.txt" && echo yes || echo no)"
}
bound "target branch changed" STUB_RETARGET=1; main_same "am B: retarget"
check "am B: ... body names the branch" yes "$(body_has 'targets `develop`')"
bound "pull request is a draft" STUB_DRAFT=1; main_same "am B: draft"
bound "pull request in an unknown state" STUB_STATE=SOMETHING_NEW; main_same "am B: unknown state"
bound "head moved before the merge" STUB_MOVE_HEAD=1; main_same "am B: head"
bound "base branch moved since the checks" STUB_MOVE_BASE=1
check "am B: ... the upstream commit did not reach main" no "$(git -C "$T/origin.git" merge-base --is-ancestor "$(git -C "$T/up" rev-parse HEAD)" main && echo yes || echo no)"
check "am B: ... body says the base moved" yes "$(body_has 'on origin, not the')"
SYNC_ENV=(env AUTO_MERGE=1 'STUB_GIT_FAIL=ls-remote origin refs/heads/main'); sy_fresh; sy_up sh -c 'echo more >>README.md'
check "am B: base branch unreadable -> pr-blocked" pr-blocked "$(sy_run)"; check "am B: ... no merge call" 0 "$(merges)"
check "am B: ... says check failed" yes "$(body_has 'check failed: cannot read `main` on origin')"
SYNC_ENV=(env AUTO_MERGE=1 STUB_VIEW_FAIL=1); sy_fresh; sy_up sh -c 'echo more >>README.md'
check "am B: pull request state unreadable after the push -> run fails (rc1), never a success outcome" rc1 "$(sy_run)"; main_same "am B: state unreadable"
check "am B: ... decision check-failed" check-failed "$(sed -n 's/^DECISION=//p' "$T/sync.out")"
check "am B: ... no merge call" 0 "$(merges)"
check "am B: ... says check failed" yes "$(grep -q 'check failed: cannot read the state of' "$T/sync.out" && echo yes || echo no)"
SYNC_ENV=(env AUTO_MERGE=1 'STUB_GIT_FAIL=ls-remote --heads origin'); sy_fresh; sy_up sh -c 'echo more >>README.md'
check "am A: listing the branches of origin fails -> run fails (rc1), nothing pushed" rc1 "$(sy_run)"; check "am A: ... no branch" 0 "$(branches | wc -l)"
check "am A: ... says check failed" yes "$(grep -q 'check failed: cannot list the branches of origin' "$T/sync.out" && echo yes || echo no)"
# somebody else merged or closed the pull request: no "blocked" report, the run is red
for st in MERGED CLOSED; do
  SYNC_ENV=(env AUTO_MERGE=1 "STUB_STATE=$st"); sy_fresh; sy_up sh -c 'echo more >>README.md'
  want=already-merged; [ "$st" = CLOSED ] && want=pr-closed
  check "am B: state $st before the merge -> run fails (rc1)" rc1 "$(sy_run)"; main_same "am B: $st"
  check "am B: ... decision $want" "$want" "$(sed -n 's/^DECISION=//p' "$T/sync.out")"
  check "am B: ... no merge call" 0 "$(merges)"
done
# GitHub's own auto-merge is a repository setting: only an exact "false" lets the run go on, and it
# is read before anything is pushed or edited
nothing_written() { check "$1: ... no branch, no pr create/edit, no merge" 000 "$(branches | wc -l)$(grep -c 'pr create\|pr edit' "$STUB_DIR/calls.log")$(merges)"; }
for v in true null ''; do
  SYNC_ENV=(env AUTO_MERGE=1 "STUB_ALLOW_AUTO=$v"); sy_fresh; sy_up sh -c 'echo more >>README.md'
  check "am B: allow_auto_merge='$v' -> run fails (rc1)" rc1 "$(sy_run)"; main_same "am B: allow_auto_merge '$v'"
  check "am B: ... decision check-failed" check-failed "$(sed -n 's/^DECISION=//p' "$T/sync.out")"
  check "am B: ... says check failed" yes "$(grep -q 'check failed: repository setting allow_auto_merge' "$T/sync.out" && echo yes || echo no)"
  nothing_written "am B: allow_auto_merge '$v'"
done
SYNC_ENV=(env AUTO_MERGE=1 STUB_API_FAIL=1); sy_fresh; sy_up sh -c 'echo more >>README.md'
check "am B: allow_auto_merge unreadable -> run fails (rc1)" rc1 "$(sy_run)"; nothing_written "am B: allow_auto_merge unreadable"
check "am B: ... decision check-failed" check-failed "$(sed -n 's/^DECISION=//p' "$T/sync.out")"
# an existing sync pull request is not edited and its branch not moved either
SYNC_ENV=(env); sy_fresh; sy_up sh -c 'echo one >>README.md'
check "am B: existing pr: first run creates" pr-created "$(sy_run)"; b1=$(branches); sha1=$(git -C "$T/origin.git" rev-parse "$b1")
sy_up sh -c 'echo two >>README.md'; SYNC_ENV=(env AUTO_MERGE=1 STUB_ALLOW_AUTO=true)
check "am B: existing pr, allow_auto_merge=true -> run fails (rc1)" rc1 "$(sy_run)"
check "am B: ... branch not moved" "$sha1" "$(git -C "$T/origin.git" rev-parse "$b1")"
check "am B: ... pr not edited" 0 "$(grep -c 'pr edit' "$STUB_DIR/calls.log")"
# a dry run writes nothing, so it does not need the setting
SYNC_ENV=(env AUTO_MERGE=1 DRY_RUN=1 STUB_API_FAIL=1); sy_fresh; sy_up sh -c 'echo more >>README.md'
check "am B: dry run does not read the setting" pr-created "$(sy_run)"
SYNC_ENV=(env AUTO_MERGE=1 STUB_ALLOW_AUTO=false); sy_fresh; sy_up sh -c 'echo more >>README.md'
check "am B: allow_auto_merge=false -> merged" merged "$(sy_run)"
# a queued merge is not a merge; a merge whose answer was lost is read back
SYNC_ENV=(env AUTO_MERGE=1 STUB_MERGE_QUEUE=1); sy_fresh; sy_up sh -c 'echo more >>README.md'
check "am B: gh pr merge returns but the pr stays open -> run fails (rc1)" rc1 "$(sy_run)"; main_same "am B: queued"
check "am B: ... decision merge-queued" merge-queued "$(sed -n 's/^DECISION=//p' "$T/sync.out")"
SYNC_ENV=(env AUTO_MERGE=1 STUB_MERGE_LOST=1); sy_fresh; sy_up sh -c 'echo more >>README.md'
check "am B: merge done but the answer was lost -> read back as merged" merged "$(sy_run)"
SYNC_ENV=(env AUTO_MERGE=1 STUB_MERGE_SQUASH=1); sy_fresh; sy_up sh -c 'echo more >>README.md'
check "am B: merged without the upstream commits -> run fails (rc1)" rc1 "$(sy_run)"
check "am B: ... decision merged-unexpected" merged-unexpected "$(sed -n 's/^DECISION=//p' "$T/sync.out")"
check "am B: ... the summary names expected and actual parents" yes "$(grep -q 'expected' "$T/sync.out" && echo yes || echo no)"
# the base moves after the last read: the merge commit has other parents than the ones that were checked
SYNC_ENV=(env AUTO_MERGE=1 STUB_MERGE_MOVE_BASE=1); sy_fresh; sy_up sh -c 'echo more >>README.md'
check "am B: base moved right before the merge -> run fails (rc1)" rc1 "$(sy_run)"
check "am B: ... decision merged-unexpected" merged-unexpected "$(sed -n 's/^DECISION=//p' "$T/sync.out")"
pushed_sha=$(git -C "$T/origin.git" rev-parse "$(branches | head -n1)")
check "am B: ... both SHAs (actual and expected parents) in the output" yes \
  "$(grep -Eq "unexpected parents: \[[0-9a-f]{40} $pushed_sha\], expected \[[0-9a-f]{40} $pushed_sha\]" "$T/sync.out" && echo yes || echo no)"
check "am B: ... actual and expected base differ" yes \
  "$(grep -E 'unexpected parents' "$T/sync.out" | sed -E 's/.*parents: \[([0-9a-f]{40}) .*expected \[([0-9a-f]{40}) .*/\1 \2/' | awk '{print ($1 != $2 && length($1) == 40) ? "yes" : "no"}')"
# the merge commit is known locally and has the expected parents, but it is not in the branch on the origin
SYNC_ENV=(env AUTO_MERGE=1 STUB_MERGE_RESET_BASE=1); sy_fresh; sy_up sh -c 'echo more >>README.md'
check "am B: merge commit not in the base branch on origin -> run fails (rc1)" rc1 "$(sy_run)"
check "am B: ... decision merged-unexpected" merged-unexpected "$(sed -n 's/^DECISION=//p' "$T/sync.out")"
check "am B: ... says it is not in the branch" yes "$(grep -q 'is not in main on origin' "$T/sync.out" && echo yes || echo no)"
# a read error after the merge is no verdict on the merge
SYNC_ENV=(env AUTO_MERGE=1 'STUB_GIT_FAIL=fetch -q origin +refs/heads/main'); sy_fresh; sy_up sh -c 'echo more >>README.md'
check "am B: fetch after the merge fails -> run fails (rc1)" rc1 "$(sy_run)"
check "am B: ... decision check-failed, not merged-unexpected" check-failed "$(sed -n 's/^DECISION=//p' "$T/sync.out")"
check "am B: ... the merge call happened once" 1 "$(merges)"
SYNC_ENV=(env AUTO_MERGE=1 'STUB_GIT_FAIL=rev-list --parents'); sy_fresh; sy_up sh -c 'echo more >>README.md'
check "am B: reading the merge commit fails -> run fails (rc1)" rc1 "$(sy_run)"
check "am B: ... decision check-failed" check-failed "$(sed -n 's/^DECISION=//p' "$T/sync.out")"
SYNC_ENV=(env AUTO_MERGE=1 'STUB_GIT_FAIL_GLOB=*--is-ancestor*refs/remotes/origin/main'); sy_fresh; sy_up sh -c 'echo more >>README.md'
check "am B: ancestor check errors -> run fails (rc1)" rc1 "$(sy_run)"
check "am B: ... decision check-failed" check-failed "$(sed -n 's/^DECISION=//p' "$T/sync.out")"
# queued only when the pull request is open; closed or merged without a commit is a failed merge
SYNC_ENV=(env AUTO_MERGE=1 STUB_MERGE_QUEUE=1 STUB_AFTER_STATE=CLOSED); sy_fresh; sy_up sh -c 'echo more >>README.md'
check "am B: call returns, pr reads CLOSED -> run fails (rc1)" rc1 "$(sy_run)"
check "am B: ... decision merge-failed, not merge-queued" merge-failed "$(sed -n 's/^DECISION=//p' "$T/sync.out")"
SYNC_ENV=(env)

# dry run writes nothing
sy_fresh; sy_up sh -c 'echo more >>README.md'
SYNC_ENV=(env DRY_RUN=1); check "sync: DRY_RUN -> pr-created decision" pr-created "$(sy_run)"; SYNC_ENV=(env)
check "sync: ... but no branch on the origin" 0 "$(branches | wc -l)"

# a long upstream backlog and long listings are cut for the body, never by a reader that closes the
# pipe early: under pipefail that SIGPIPE (exit 141) ended the whole run before any output
sy_fresh; cd "$T/up" || exit 1
for i in $(seq 1 400); do git commit -q --allow-empty -m "upstream commit $i $(printf 'x%.0s' $(seq 1 150))"; done
for i in $(seq 1 3000); do echo "fetch('https://example.invalid/$i')"; done >plug/hooks/big.ts
git add -A; git commit -qm "many reach lines"
check "sync: ... setup has 401 upstream commits and 3000 reach lines" "401 3000" "$(git rev-list --count HEAD ^"$(git rev-list --max-parents=0 HEAD)") $(git show HEAD:plug/hooks/big.ts | wc -l | tr -d ' ')"
SYNC_ENV=(env DRY_RUN=1); check "sync: 400 upstream commits and 3000 hits -> no SIGPIPE, pr-created" pr-created "$(sy_run)"; SYNC_ENV=(env)
check "sync: ... commit list cut at 100 lines plus the total" "100 1" "$(awk '/^## Upstream commits/ { s = 1; next } s && /^````$/ { f++; if (f == 2) exit; next } s && f == 1 && /^[0-9a-f]+ / { n++ } s && f == 1 && /^\.\.\. \(401 commits in total\)$/ { t++ } END { print n + 0, t + 0 }' "$T/sync.out")"
check "sync: ... hit listing cut at 20 lines with the omission note" "20 1" "$(grep -c "^  [0-9]*:fetch('https://example.invalid/" "$T/sync.out") $(grep -c '^  \.\.\. (more lines omitted)' "$T/sync.out")"
check "no-early-close: every head behind a pipe drains the rest" 0 "$(cat "$root/sync.sh" "$root/capability-diff.sh" | grep -E '\|[[:space:]]*\{?[[:space:]]*head([[:space:]]|$)' | grep -vcE '\{[[:space:]]*head [^;]*;[[:space:]]*cat >/dev/null;[[:space:]]*\}')"
check "no-early-close: ... the check sees a head without the drain" 1 "$(printf '%s\n' 'x | { head -n 20; } | y' | grep -E '\|[[:space:]]*\{?[[:space:]]*head([[:space:]]|$)' | grep -vcE '\{[[:space:]]*head [^;]*;[[:space:]]*cat >/dev/null;[[:space:]]*\}')"

# structure: the single push in sync.sh is the guarded one, and it refuses other refs
check "sync: exactly one git push in sync.sh" 1 "$(grep -c 'git push' "$root/sync.sh")"
pf=$(sed -n '/^push_sync_branch()/,/^}/p' "$root/sync.sh")
check "sync: push_sync_branch refuses main" 9 "$(bash -c "die() { echo \"\$*\" >&2; exit 9; }; $pf; push_sync_branch main ''" >/dev/null 2>&1; echo $?)"
check "sync: push_sync_branch lets the sync namespace through to git" yes "$(bash -c "die() { exit 9; }; git() { echo PUSH; }; $pf; push_sync_branch upstream-sync/x ''" 2>&1 | grep -q PUSH && echo yes || echo no)"

echo "---- $pass passed, $fail failed"
[ "$fail" -eq 0 ]
