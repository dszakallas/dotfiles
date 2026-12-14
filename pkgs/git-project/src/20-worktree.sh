# shellcheck shell=bash
# shellcheck disable=SC2154 # REPO_DIR and WORKTREE_DIR are set in main

cmd_worktree_add() {
  local fetch=false
  local no_submodules=false
  local positional_args=()
  while [ $# -gt 0 ]; do
    case "$1" in
      --fetch)
        fetch=true
        shift
        ;;
      --no-submodules)
        no_submodules=true
        shift
        ;;
      *)
        positional_args+=("$1")
        shift
        ;;
    esac
  done

  if [ ${#positional_args[@]} -lt 2 ] || [ ${#positional_args[@]} -gt 3 ] || [ -z "${positional_args[0]}" ] || [ -z "${positional_args[1]}" ]; then
    echo "error: worktree add requires <project-name> and <wt-name>" >&2
    echo "usage: git project worktree add [--fetch] [--no-submodules] <project-name> <wt-name> [start-point]" >&2
    return 1
  fi

  local project_name="${positional_args[0]%.git}"
  local wt_name="${positional_args[1]}"
  local start_point="${positional_args[2]:-}"
  validate_path_component "project name" "$project_name"
  validate_worktree_name "$wt_name"
  local target_repo="$REPO_DIR/${project_name}.git"
  local target_worktree="$WORKTREE_DIR/$wt_name"

  if [ ! -d "$target_repo" ]; then
    echo "error: bare repository does not exist at '$target_repo'" >&2
    return 1
  fi

  if [ -e "$target_worktree" ]; then
    echo "error: worktree path already exists at '$target_worktree'" >&2
    return 1
  fi

  if [ -n "$start_point" ] && git -C "$target_repo" rev-parse --verify --quiet "refs/heads/$wt_name" >/dev/null; then
    echo "error: branch '$wt_name' already exists; omit the start point to attach it or choose a new worktree name" >&2
    return 1
  fi

  (
    cd "$target_repo" || exit 1
    if [ "$fetch" = true ]; then
      echo "Fetching remote branches..."
      git fetch --prune origin
    fi

    if [ -n "$start_point" ]; then
      git worktree add -b "$wt_name" "$target_worktree" "$start_point"
    else
      # No start-point provided: use worktree name, creating branch if necessary
      if git rev-parse --verify --quiet "refs/heads/$wt_name" >/dev/null; then
        echo "Branch '$wt_name' already exists. Checking out into worktree..."
        git worktree add "$target_worktree" "$wt_name"
      elif git rev-parse --verify --quiet "refs/remotes/origin/$wt_name" >/dev/null; then
        echo "Branch '$wt_name' found on origin. Tracking remote branch..."
        git worktree add -b "$wt_name" "$target_worktree" "origin/$wt_name"
      else
        echo "Creating new branch '$wt_name'..."
        git worktree add -b "$wt_name" "$target_worktree"
      fi
    fi
  )

  if [ "$no_submodules" = false ]; then
    attach_worktree_submodules "$target_worktree"
  fi
}

cmd_worktree_remove() {
  local force=false
  local positional_args=()
  while [ $# -gt 0 ]; do
    case "$1" in
      -f|--force)
        force=true
        shift
        ;;
      *)
        positional_args+=("$1")
        shift
        ;;
    esac
  done

  if [ ${#positional_args[@]} -lt 2 ] || [ -z "${positional_args[0]}" ] || [ -z "${positional_args[1]}" ]; then
    echo "error: worktree remove requires <project-name> and <wt-name>" >&2
    echo "usage: git project worktree remove [-f|--force] <project-name> <wt-name>" >&2
    return 1
  fi

  local project_name="${positional_args[0]%.git}"
  local wt_name="${positional_args[1]}"
  validate_path_component "project name" "$project_name"
  validate_worktree_name "$wt_name"
  local target_repo="$REPO_DIR/${project_name}.git"
  local target_worktree="$WORKTREE_DIR/$wt_name"

  if [ ! -d "$target_repo" ]; then
    echo "error: bare repository does not exist at '$target_repo'" >&2
    return 1
  fi

  if [ ! -d "$target_worktree" ]; then
    echo "error: worktree directory does not exist at '$target_worktree'" >&2
    return 1
  fi

  remove_worktree_tree "$target_repo" "$target_worktree" "$force"
}

cmd_worktree_list() {
  if [ $# -lt 1 ] || [ -z "$1" ]; then
    echo "error: worktree list requires <project-name>" >&2
    echo "usage: git project worktree list <project-name>" >&2
    return 1
  fi

  local project_name="${1%.git}"
  validate_path_component "project name" "$project_name"
  local target_repo="$REPO_DIR/${project_name}.git"

  if [ ! -d "$target_repo" ]; then
    echo "error: bare repository does not exist at '$target_repo'" >&2
    return 1
  fi

  git -C "$target_repo" worktree list
}

cmd_get_reponame() {
  if ! git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    echo "error: not inside a git worktree" >&2
    return 1
  fi

  local toplevel
  toplevel=$(git rev-parse --show-toplevel 2>/dev/null)
  if [ -z "$toplevel" ]; then
    echo "error: unable to determine worktree top-level" >&2
    return 1
  fi

  if [ -d "$toplevel/.git" ]; then
    basename "$toplevel"
  elif [ -f "$toplevel/.git" ]; then
    local common_dir
    common_dir=$(cd "$toplevel" && cd "$(git rev-parse --git-common-dir)" && pwd -P)
    if [ "$(git --git-dir="$common_dir" rev-parse --is-bare-repository 2>/dev/null)" = "true" ]; then
      local repo_name
      repo_name=$(basename "$common_dir")
      echo "${repo_name%.git}"
    else
      basename "$(dirname "$common_dir")"
    fi
  else
    echo "error: unknown git layout in $toplevel" >&2
    return 1
  fi
}
