#!/usr/bin/env bash
# paths.sh - sourced by sync.sh and capability-diff.sh: the one place that decides what a
# plugin_path means, so the scan and the manifest check cannot read the same entry differently.
#
# normalize_plugin_path <path>  prints the path as a plain repository-relative directory name:
#   leading "./", doubled "/", "." components and a trailing "/" are dropped ("plug/." -> "plug",
#   "./a//b/" -> "a/b"); the repository root is ".".
# Returns 1 (prints nothing) for an empty path, an absolute path, a ".." component, a leading ":"
# (git pathspec magic), a newline or a glob character (* ? [ \): a plugin_path is a literal directory.
normalize_plugin_path() {
  local p=$1 seg out="" segs
  case $p in '' | /* | :* | *$'\n'* | *'*'* | *'?'* | *'['* | *'\'*) return 1 ;; esac
  IFS=/ read -r -a segs <<<"$p"
  for seg in "${segs[@]}"; do
    case $seg in
      '' | .) continue ;;
      ..) return 1 ;;
    esac
    out=${out:+$out/}$seg
  done
  printf '%s\n' "${out:-.}"
}
