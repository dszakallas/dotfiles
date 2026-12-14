# shellcheck shell=bash
# shellcheck disable=SC2154 # REPO_DIR and WORKTREE_DIR are set in main

usage() {
  cat <<'EOF'
git-project - Automate bare repositories, isolated agent worktrees, and beads

Usage:
  git project clone [--no-worktree | --worktree-name <name>] [--no-beads] [--no-submodules] <remote-url> [<project-name>]
  git project init [--no-worktree | --worktree-name <name>] [--no-beads] [--no-submodules] <project-name>
  git project init --all
  git project delete [-f|--force] <project-name>
  git project migrate [--dry-run] [--project-name <name>] [--keep-backup] [--fsck] <path>...
  git project migrate --all [--yes] [--keep-backup] [--fsck]
  git project worktree add [--fetch] [--no-submodules] <project-name> <wt-name> [start-point]
  git project worktree remove [-f|--force] <project-name> <wt-name>
  git project worktree list <project-name>
  git project submodule status [--recursive] [<path>...]
  git project submodule update [--recursive] [--fetch] [<path>...]
  git project submodule add [--project <name>] [--name <name>] [-b <branch>] <url> <path>
  git project get-reponame

Configuration (in order of precedence):
  1. Environment variables:
       GIT_PROJECT_REPOS_ROOT      Path to bare repositories directory
       GIT_PROJECT_WORKTREES_ROOT  Path to worktrees directory
  2. Git configuration [project] section:
       git config project.reposRoot <path>
       git config project.worktreesRoot <path>
  3. Defaults:
       reposRoot:     ~/projects/repos
       worktreesRoot: ~/projects/worktrees
EOF
}

main() {
  if [ $# -lt 1 ]; then
    usage >&2
    exit 1
  fi

  REPO_DIR=$(resolve_repo_dir)
  WORKTREE_DIR=$(resolve_worktree_dir)
  mkdir -p "$REPO_DIR" "$WORKTREE_DIR"
  # shellcheck disable=SC2034 # used by submodule and migrate modules
  REPO_DIR_CANON=$(canonical_dir "$REPO_DIR")

  local cmd="$1"
  shift

  case "$cmd" in
    clone)
      cmd_clone "$@"
      ;;
    init)
      cmd_init "$@"
      ;;
    delete)
      cmd_delete "$@"
      ;;
    get-reponame)
      cmd_get_reponame "$@"
      ;;
    migrate)
      cmd_migrate "$@"
      ;;
    worktree)
      if [ $# -lt 1 ]; then
        echo "error: missing worktree subcommand (add, remove, list)" >&2
        usage >&2
        exit 1
      fi
      local subcmd="$1"
      shift
      case "$subcmd" in
        add)
          cmd_worktree_add "$@"
          ;;
        remove|rm)
          cmd_worktree_remove "$@"
          ;;
        list|ls)
          cmd_worktree_list "$@"
          ;;
        *)
          echo "error: unknown worktree subcommand '$subcmd'" >&2
          usage >&2
          exit 1
          ;;
      esac
      ;;
    submodule)
      if [ $# -lt 1 ]; then
        echo "error: missing submodule subcommand (status, update, add)" >&2
        usage >&2
        exit 1
      fi
      local subcmd="$1"
      shift
      case "$subcmd" in
        status)
          cmd_submodule_status "$@"
          ;;
        update)
          cmd_submodule_update "$@"
          ;;
        add)
          cmd_submodule_add "$@"
          ;;
        *)
          echo "error: unknown submodule subcommand '$subcmd'" >&2
          usage >&2
          exit 1
          ;;
      esac
      ;;
    -h|--help|help)
      usage
      exit 0
      ;;
    *)
      echo "error: unknown command '$cmd'" >&2
      usage >&2
      exit 1
      ;;
  esac
}

main "$@"
