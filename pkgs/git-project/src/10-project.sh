# shellcheck shell=bash
# shellcheck disable=SC2154 # REPO_DIR and WORKTREE_DIR are set in main

parse_initial_worktree_options() {
  INITIAL_NO_WORKTREE=false
  INITIAL_WORKTREE_NAME=""
  INITIAL_NO_BEADS=false
  INITIAL_NO_SUBMODULES=false
  INITIAL_ALL=false
  INITIAL_POSITIONAL_ARGS=()

  while [ $# -gt 0 ]; do
    case "$1" in
      --no-worktree)
        if [ "$INITIAL_NO_WORKTREE" = true ]; then
          echo "error: --no-worktree may only be specified once" >&2
          return 1
        fi
        INITIAL_NO_WORKTREE=true
        shift
        ;;
      --no-beads)
        if [ "$INITIAL_NO_BEADS" = true ]; then
          echo "error: --no-beads may only be specified once" >&2
          return 1
        fi
        INITIAL_NO_BEADS=true
        shift
        ;;
      --no-submodules)
        INITIAL_NO_SUBMODULES=true
        shift
        ;;
      --all)
        if [ "$INITIAL_ALL" = true ]; then
          echo "error: --all may only be specified once" >&2
          return 1
        fi
        INITIAL_ALL=true
        shift
        ;;
      --worktree-name)
        if [ $# -lt 2 ] || [ -z "$2" ]; then
          echo "error: --worktree-name requires a value" >&2
          return 1
        fi
        INITIAL_WORKTREE_NAME="$2"
        shift 2
        ;;
      --worktree-name=*)
        INITIAL_WORKTREE_NAME="${1#--worktree-name=}"
        if [ -z "$INITIAL_WORKTREE_NAME" ]; then
          echo "error: --worktree-name requires a value" >&2
          return 1
        fi
        shift
        ;;
      --)
        shift
        INITIAL_POSITIONAL_ARGS+=("$@")
        break
        ;;
      -*)
        echo "error: unknown option '$1'" >&2
        return 1
        ;;
      *)
        INITIAL_POSITIONAL_ARGS+=("$1")
        shift
        ;;
    esac
  done

  if [ "$INITIAL_NO_WORKTREE" = true ] && [ -n "$INITIAL_WORKTREE_NAME" ]; then
    echo "error: --no-worktree and --worktree-name cannot be used together" >&2
    return 1
  fi
}

create_initial_worktree() {
  local target_repo="$1"
  local target_worktree="$2"

  echo "Creating initial worktree at '$target_worktree'..."
  if git -C "$target_repo" rev-parse --verify --quiet HEAD >/dev/null; then
    local initial_branch
    if ! initial_branch=$(git -C "$target_repo" symbolic-ref --quiet --short HEAD); then
      echo "error: could not determine the default branch" >&2
      return 1
    fi
    if git -C "$target_repo" show-ref --verify --quiet "refs/remotes/origin/$initial_branch"; then
      git -C "$target_repo" branch --set-upstream-to="origin/$initial_branch" "$initial_branch" 2>/dev/null || true
    fi
    git -C "$target_repo" worktree add "$target_worktree" "$initial_branch"
  else
    git -C "$target_repo" worktree add --orphan -b main "$target_worktree"
  fi
}

# Clones <remote-url> into the bare repository <target> with remote-tracking
# branches, the layout every project shares.
clone_bare_repo() {
  local remote_url="$1"
  local target_repo="$2"

  echo "Cloning bare repository to '$target_repo'..."
  git clone --bare "$remote_url" "$target_repo" || return 1

  # Explicit checks: callers may run this where errexit is suspended.
  echo "Configuring fetch refspec..."
  git -C "$target_repo" config remote.origin.fetch "+refs/heads/*:refs/remotes/origin/*" || return 1
  echo "Fetching remote branches..."
  git -C "$target_repo" fetch || return 1
  git -C "$target_repo" remote set-head origin --auto 2>/dev/null || true
}

cmd_clone() {
  parse_initial_worktree_options "$@" || return 1
  if [ "$INITIAL_ALL" = true ]; then
    echo "error: unknown option '--all'" >&2
    return 1
  fi
  if [ ${#INITIAL_POSITIONAL_ARGS[@]} -lt 1 ] || [ ${#INITIAL_POSITIONAL_ARGS[@]} -gt 2 ] || [ -z "${INITIAL_POSITIONAL_ARGS[0]}" ]; then
    echo "error: clone requires <remote-url> [<project-name>]" >&2
    echo "usage: git project clone [--no-worktree | --worktree-name <name>] [--no-beads] [--no-submodules] <remote-url> [<project-name>]" >&2
    return 1
  fi

  local remote_url="${INITIAL_POSITIONAL_ARGS[0]}"
  local project_name
  if [ ${#INITIAL_POSITIONAL_ARGS[@]} -eq 2 ]; then
    if [ -z "${INITIAL_POSITIONAL_ARGS[1]}" ]; then
      echo "error: project name cannot be empty" >&2
      return 1
    fi
    project_name="${INITIAL_POSITIONAL_ARGS[1]%.git}"
    validate_path_component "project name" "$project_name"
  else
    resolve_project_for_url "$remote_url" || return 1
    if [ "$RESOLVED_SOURCE" = "existing" ]; then
      echo "error: repository for '$remote_url' already exists as project '$RESOLVED_PROJECT' ('$REPO_DIR/${RESOLVED_PROJECT}.git')" >&2
      echo "  use 'git project worktree add $RESOLVED_PROJECT <wt-name>' to add a worktree, or pass an explicit <project-name>" >&2
      return 1
    fi
    project_name="$RESOLVED_PROJECT"
  fi
  local target_repo="$REPO_DIR/${project_name}.git"
  local wt_name="${INITIAL_WORKTREE_NAME:-$project_name}"
  local target_worktree="$WORKTREE_DIR/$wt_name"

  if [ -e "$target_repo" ]; then
    echo "error: repository path already exists at '$target_repo'" >&2
    return 1
  fi

  if [ "$INITIAL_NO_WORKTREE" = false ]; then
    validate_path_component "worktree name" "$wt_name"
    if [ -e "$target_worktree" ]; then
      echo "error: worktree path already exists at '$target_worktree'" >&2
      return 1
    fi
  fi

  if [ "$INITIAL_NO_BEADS" = false ]; then
    require_bd || return 1
  fi

  clone_bare_repo "$remote_url" "$target_repo"
  index_add_project "$project_name" "$remote_url"

  if [ "$INITIAL_NO_WORKTREE" = true ]; then
    if [ "$INITIAL_NO_BEADS" = false ]; then
      init_project_beads "$project_name" "$target_repo"
    fi
    echo "Successfully cloned bare repository at '$target_repo'."
    return 0
  fi

  create_initial_worktree "$target_repo" "$target_worktree"

  if [ "$INITIAL_NO_BEADS" = false ]; then
    init_project_beads "$project_name" "$target_repo"
  fi

  echo "Successfully cloned '$project_name' with worktree at '$target_worktree'."

  if [ "$INITIAL_NO_SUBMODULES" = false ]; then
    attach_worktree_submodules "$target_worktree"
  fi
}

cmd_init() {
  parse_initial_worktree_options "$@" || return 1

  if [ "$INITIAL_ALL" = true ]; then
    if [ ${#INITIAL_POSITIONAL_ARGS[@]} -gt 0 ]; then
      echo "error: --all does not take a <project-name> argument" >&2
      return 1
    fi
    if [ -n "$INITIAL_WORKTREE_NAME" ]; then
      echo "error: --all and --worktree-name cannot be used together" >&2
      return 1
    fi
    if [ "$INITIAL_NO_BEADS" = false ]; then
      require_bd || return 1
    fi
    local entry project_name count=0
    for entry in "$REPO_DIR"/*.git; do
      [ -d "$entry" ] || continue
      [ "$(git --git-dir="$entry" rev-parse --is-bare-repository 2>/dev/null)" = "true" ] || continue
      project_name=$(basename "$entry")
      project_name="${project_name%.git}"
      if [ "$INITIAL_NO_BEADS" = false ]; then
        init_project_beads "$project_name" "$entry"
      fi
      count=$((count + 1))
    done
    echo "Reinitialized $count project(s) in '$REPO_DIR'."
    return 0
  fi

  if [ ${#INITIAL_POSITIONAL_ARGS[@]} -ne 1 ] || [ -z "${INITIAL_POSITIONAL_ARGS[0]}" ]; then
    echo "error: init requires <project-name> or --all" >&2
    echo "usage: git project init [--no-worktree | --worktree-name <name>] [--no-beads] [--no-submodules] <project-name>" >&2
    echo "       git project init --all" >&2
    return 1
  fi

  local project_name="${INITIAL_POSITIONAL_ARGS[0]%.git}"
  validate_path_component "project name" "$project_name"
  local target_repo="$REPO_DIR/${project_name}.git"
  local wt_name="${INITIAL_WORKTREE_NAME:-$project_name}"
  local target_worktree="$WORKTREE_DIR/$wt_name"

  if [ "$INITIAL_NO_WORKTREE" = false ]; then
    validate_path_component "worktree name" "$wt_name"
  fi

  if [ "$INITIAL_NO_BEADS" = false ]; then
    require_bd || return 1
  fi

  if [ -e "$target_repo" ]; then
    if [ ! -d "$target_repo" ] || [ "$(git --git-dir="$target_repo" rev-parse --is-bare-repository 2>/dev/null)" != "true" ]; then
      echo "error: repository path '$target_repo' exists and is not a bare git repository" >&2
      return 1
    fi
    echo "Bare repository already exists at '$target_repo'."
    local submodules_ok=true

    if [ "$INITIAL_NO_WORKTREE" = false ]; then
      if [ -e "$target_worktree" ]; then
        echo "Worktree already exists at '$target_worktree'; skipping."
      elif [ -n "$INITIAL_WORKTREE_NAME" ] || [ "$(git -C "$target_repo" worktree list --porcelain | grep -c '^worktree ')" -le 1 ]; then
        create_initial_worktree "$target_repo" "$target_worktree"
        if [ "$INITIAL_NO_SUBMODULES" = false ]; then
          attach_worktree_submodules "$target_worktree" || submodules_ok=false
        fi
      fi
    fi

    if [ "$INITIAL_NO_BEADS" = false ]; then
      init_project_beads "$project_name" "$target_repo"
    fi

    echo "Successfully reinitialized '$project_name'."
    if [ "$submodules_ok" = false ]; then
      return 1
    fi
    return 0
  fi

  if [ "$INITIAL_NO_WORKTREE" = false ] && [ -e "$target_worktree" ]; then
    echo "error: worktree path already exists at '$target_worktree'" >&2
    return 1
  fi

  echo "Initializing bare repository at '$target_repo'..."
  git init --bare --initial-branch=main "$target_repo"

  if [ "$INITIAL_NO_WORKTREE" = true ]; then
    if [ "$INITIAL_NO_BEADS" = false ]; then
      init_project_beads "$project_name" "$target_repo"
    fi
    echo "Successfully initialized bare repository at '$target_repo'."
    return 0
  fi

  create_initial_worktree "$target_repo" "$target_worktree"

  if [ "$INITIAL_NO_BEADS" = false ]; then
    init_project_beads "$project_name" "$target_repo"
  fi

  echo "Successfully initialized '$project_name' with worktree at '$target_worktree'."
}

cmd_delete() {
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

  if [ ${#positional_args[@]} -ne 1 ] || [ -z "${positional_args[0]}" ]; then
    echo "error: delete requires <project-name>" >&2
    echo "usage: git project delete [-f|--force] <project-name>" >&2
    return 1
  fi

  local project_name="${positional_args[0]%.git}"
  validate_path_component "project name" "$project_name"
  local target_repo="$REPO_DIR/${project_name}.git"

  if [ ! -d "$target_repo" ]; then
    echo "error: bare repository does not exist at '$target_repo'" >&2
    return 1
  fi

  local target_repo_canonical
  target_repo_canonical=$(cd "$target_repo" && pwd -P)

  echo "Discovering active worktrees for '$project_name'..."
  local wt_dirs=()
  while IFS= read -r line; do
    case "$line" in
      worktree\ *)
        local wt_dir="${line#worktree }"
        local wt_canonical=""
        if [ -d "$wt_dir" ]; then
          wt_canonical=$(cd "$wt_dir" 2>/dev/null && pwd -P || true)
        fi
        if [ -n "$wt_canonical" ] && [ "$wt_canonical" = "$target_repo_canonical" ]; then
          continue
        fi
        if [ "$wt_dir" = "$target_repo" ]; then
          continue
        fi
        wt_dirs+=("$wt_dir")
        ;;
    esac
  done < <(cd "$target_repo" && git worktree list --porcelain)

  # A checkout serving as another project's submodule belongs to that
  # superproject's worktree; refuse even with --force.
  local nested=()
  for wt_dir in "${wt_dirs[@]}"; do
    if is_nested_checkout "$wt_dir"; then
      nested+=("$wt_dir")
    fi
  done
  if [ ${#nested[@]} -gt 0 ]; then
    echo "error: '$project_name' is checked out as a submodule in other projects' worktrees:" >&2
    for wt_dir in "${nested[@]}"; do
      echo "  $wt_dir" >&2
    done
    echo "remove those superproject worktrees first" >&2
    return 1
  fi

  if [ ${#wt_dirs[@]} -gt 0 ] && [ "$force" = false ]; then
    echo "error: repository has active worktrees; rerun with --force to remove them" >&2
    return 1
  fi

  if [ "$force" = true ]; then
    for wt_dir in "${wt_dirs[@]}"; do
      echo "Removing worktree: '$wt_dir'"
      remove_worktree_tree "$target_repo" "$wt_dir" true
    done
  fi

  git -C "$target_repo" worktree prune

  echo "Deleting bare repository: '$target_repo'"
  rm -rf "$target_repo"
  echo "Successfully deleted '$project_name' repository and associated worktrees."
}
