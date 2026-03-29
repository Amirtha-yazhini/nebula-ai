#!/usr/bin/env bash
# Nebula - Git Tools

tool_git_check() {
  command -v git &>/dev/null || { echo "[nebula] git not installed" >&2; return 1; }
  git rev-parse --git-dir &>/dev/null 2>&1 || { echo "[nebula] Not a git repository" >&2; return 1; }
}

tool_git_status()  { tool_git_check || return 1; git status; }
tool_git_log()     { tool_git_check || return 1; git log --oneline --graph --decorate -"${1:-10}"; }
tool_git_branch()  { tool_git_check || return 1; git branch --show-current; }

tool_git_diff() {
  tool_git_check || return 1
  local staged="$1" file="$2"
  [[ "$staged" == "staged" ]] && git diff --cached -- "$file" || git diff -- "$file"
}

tool_git_commit() {
  tool_git_check || return 1
  [[ -z "$1" ]] && { echo "[nebula] Usage: nebula commit \"<message>\"" >&2; return 1; }
  git add -A && git commit -m "$1"
}
