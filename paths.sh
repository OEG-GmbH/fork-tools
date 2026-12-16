#!/usr/bin/env bash
# paths.sh - sourced by sync.sh and capability-diff.sh: the one place that decides what a
# plugin_path means, so the scan and the manifest check cannot read the same entry differently.
#
# normalize_plugin_path <path>  prints the path as a plain repository-relative directory name:
#   leading "./", doubled "/", "." components and a trailing "/" are dropped ("plug/." -> "plug",
#   "./a//b/" -> "a/b"); the repository root is ".".
# Returns 1 (prints nothing) for an empty path, an absolute path, a ".." component, a leading ":"
# (git pathspec magic), a newline or a glob character (* ? [ \): a plugin_path is a literal directory.
_plugin_path_literal() { # 0 = a plain relative path: no pathspec magic, glob, newline or absolute root
  case $1 in '' | /* | :* | *$'\n'* | *'*'* | *'?'* | *'['* | *'\'*) return 1 ;; esac
}
normalize_plugin_path() {
  local p=$1 seg out="" segs
  _plugin_path_literal "$p" || return 1
  IFS=/ read -r -a segs <<<"$p"
  for seg in "${segs[@]}"; do
    case $seg in
      '' | .) continue ;;
      ..) return 1 ;;
    esac
    out=${out:+$out/}$seg
  done
  # Dropping "./" can turn "./:(top)x" into pathspec magic: the result is checked again.
  _plugin_path_literal "${out:-.}" || return 1
  printf '%s\n' "${out:-.}"
}
