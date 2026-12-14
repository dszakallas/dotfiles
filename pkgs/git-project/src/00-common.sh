# shellcheck shell=bash
set -euo pipefail

expand_path() {
  local raw_path="$1"
  case "$raw_path" in
    \~)
      printf "%s" "$HOME"
      ;;
    \~/*)
      printf "%s/%s" "$HOME" "${raw_path#"~/"}"
      ;;
    *)
      printf "%s" "$raw_path"
      ;;
  esac
}

get_git_config_path() {
  local val
  if val=$(git config --path --get "$1" 2>/dev/null) && [ -n "$val" ]; then
    printf "%s" "$val"
    return 0
  fi
  return 1
}

validate_path_component() {
  local kind="$1"
  local name="$2"

  case "$name" in
    ""|.|..|-*|*/*|*\\*|*$'\n'*|*$'\r'*)
      echo "error: invalid $kind '$name'" >&2
      return 1
      ;;
  esac
}

validate_worktree_name() {
  local wt_name="$1"

  validate_path_component "worktree name" "$wt_name"
  if ! git check-ref-format --branch "$wt_name" >/dev/null 2>&1; then
    echo "error: invalid worktree branch name '$wt_name'" >&2
    return 1
  fi
}

resolve_repo_dir() {
  if [ -n "${GIT_PROJECT_REPOS_ROOT:-}" ]; then
    expand_path "$GIT_PROJECT_REPOS_ROOT"
    return 0
  fi
  local cfg_path
  if cfg_path=$(get_git_config_path "project.reposRoot"); then
    printf "%s" "$cfg_path"
    return 0
  fi
  expand_path "$HOME/projects/repos"
}

resolve_worktree_dir() {
  if [ -n "${GIT_PROJECT_WORKTREES_ROOT:-}" ]; then
    expand_path "$GIT_PROJECT_WORKTREES_ROOT"
    return 0
  fi
  local cfg_path
  if cfg_path=$(get_git_config_path "project.worktreesRoot"); then
    printf "%s" "$cfg_path"
    return 0
  fi
  expand_path "$HOME/projects/worktrees"
}

require_bd() {
  if ! command -v bd >/dev/null 2>&1; then
    echo "error: 'bd' command line utility is required" >&2
    return 1
  fi
}

init_project_beads() {
  local project_name="$1"
  local target_repo="$2"
  local beads_dir="$target_repo/.beads"

  if [ -f "$beads_dir/metadata.json" ]; then
    echo "Beads already initialized at '$beads_dir'; skipping."
    return 0
  fi

  require_bd || return 1

  mkdir -p "$beads_dir"
  echo "Initializing beads at '$beads_dir'..."
  (
    cd "$target_repo"
    BEADS_DIR="$beads_dir" bd init --non-interactive --skip-agents --skip-hooks --init-if-missing --stealth --prefix "$project_name"
  )
}

canonical_dir() {
  (cd "$1" 2>/dev/null && pwd -P)
}

read_gitdir_pointer() {
  local line
  line=$(head -n1 "$1" 2>/dev/null) || return 1
  case "$line" in
    gitdir:\ *)
      printf "%s" "${line#gitdir: }"
      ;;
    *)
      return 1
      ;;
  esac
}

# Derive the project name from the basename of the origin fetch URL, accepting
# both scp-style and URL-style remotes.
derive_project_name() {
  local url="$1"
  url="${url%/}"
  url="${url%.git}"
  url="${url##*/}"
  url="${url##*:}"
  [ -n "$url" ] || return 1
  printf "%s" "$url"
}
