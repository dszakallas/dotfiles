# shellcheck shell=bash
# shellcheck disable=SC2154 # REPO_DIR and REPO_DIR_CANON are set in main

# Submodules of a managed superproject are linked worktrees of their own
# projects, detached at the recorded gitlink, so one upstream repository maps to
# one bare repository however many superprojects check it out.
#
# Stock git must regard these submodules as inactive. Recursive checkout, reset
# and pull rewrite the .git file of an active submodule to point into
# $GIT_DIR/modules, and `git submodule update` makes a private clone of an
# active submodule that is not populated. The guards written by
# write_submodule_guards keep stock git away from them.
#
# Nothing in this file deletes files. Checkouts are only created in missing or
# empty directories, moved with a non-forced checkout, or repaired with
# `git worktree repair`; anything else is reported and left alone.

SUBMODULE_NONE_PATHSPEC=':(literal).git-project/none'

sm_error() {
  SM_ERRORS=$((SM_ERRORS + 1))
  echo "error: $1" >&2
}

canonical_path() {
  local parent
  parent=$(canonical_dir "$(dirname "$1")") || return 1
  printf "%s/%s" "$parent" "$(basename "$1")"
}

validate_submodule_path() {
  case "$1" in
    ""|.|..|/*|-*|../*|*/..|*/../*|./*|*/.|*/./*|*//*|*$'\n'*|*$'\r'*)
      echo "error: unsafe submodule path '$1'" >&2
      return 1
      ;;
  esac
}

# Prints "<name><TAB><path>" for every submodule declared in <wt>/.gitmodules.
list_submodules() {
  local wt="$1" entry key name
  [ -f "$wt/.gitmodules" ] || return 0
  while IFS= read -r -d '' entry; do
    key="${entry%%$'\n'*}"
    name="${key#submodule.}"
    name="${name%.path}"
    printf "%s\t%s\n" "$name" "${entry#*$'\n'}"
  done < <(git config -z -f "$wt/.gitmodules" --get-regexp '^submodule\..*\.path$' 2>/dev/null || true)
}

# Prints the commit recorded in the index of <wt> for the gitlink at <path>.
read_gitlink() {
  local entry
  entry=$(git -C "$1" ls-files -s -- ":(literal)$2" | head -n1)
  case "$entry" in
    160000\ *) ;;
    *) return 1 ;;
  esac
  entry="${entry#160000 }"
  printf "%s" "${entry%% *}"
}

# The URL relative submodule URLs resolve against: the remote of the current
# branch's upstream, falling back to origin.
superproject_remote_url() {
  local wt="$1" branch remote=""
  if branch=$(git -C "$wt" symbolic-ref --quiet --short HEAD 2>/dev/null); then
    remote=$(git -C "$wt" config --get "branch.$branch.remote" 2>/dev/null || true)
  fi
  if [ -z "$remote" ] || [ "$remote" = "." ]; then
    remote=origin
  fi
  git -C "$wt" config --get "remote.$remote.url"
}

resolve_relative_url() {
  local base="${1%/}" rel="$2" sep="/"
  while :; do
    case "$rel" in
      ./*)
        rel="${rel#./}"
        ;;
      ../*)
        rel="${rel#../}"
        case "$base" in
          */*) base="${base%/*}" ;;
          *:*) base="${base%:*}"; sep=":" ;;
          *)
            echo "error: cannot resolve '$2' against '$1'" >&2
            return 1
            ;;
        esac
        ;;
      *)
        break
        ;;
    esac
  done
  printf "%s%s%s" "$base" "$sep" "$rel"
}

# Makes <url> absolute, resolving ./ and ../ against the superproject at <wt>.
absolute_submodule_url() {
  local wt="$1" url="$2" base
  case "$url" in
    ./*|../*)
      if ! base=$(superproject_remote_url "$wt") || [ -z "$base" ]; then
        echo "error: cannot resolve relative url '$url': the superproject has no remote" >&2
        return 1
      fi
      resolve_relative_url "$base" "$url"
      ;;
    *)
      printf "%s" "$url"
      ;;
  esac
}

submodule_url() {
  local wt="$1" name="$2" url
  if ! url=$(git config -f "$wt/.gitmodules" --get "submodule.$name.url") || [ -z "$url" ]; then
    echo "error: submodule '$name' has no url in .gitmodules" >&2
    return 1
  fi
  absolute_submodule_url "$wt" "$url"
}

# Sets SM_PROJECT and SM_SOURCE for submodule <name> of <wt>. Precedence: the
# superproject's config, .gitmodules, project.<name>.url, a matching origin,
# the URL basename.
resolve_submodule_project() {
  local wt="$1" name="$2" url="$3" value
  SM_PROJECT=""
  SM_SOURCE=""
  if value=$(git -C "$wt" config --get "submodule.$name.project" 2>/dev/null) && [ -n "$value" ]; then
    SM_PROJECT="$value"
    SM_SOURCE=config
  elif value=$(git config -f "$wt/.gitmodules" --get "submodule.$name.project" 2>/dev/null) && [ -n "$value" ]; then
    SM_PROJECT="$value"
    SM_SOURCE=gitmodules
  elif resolve_project_for_url "$url"; then
    SM_PROJECT="$RESOLVED_PROJECT"
    if [ "$RESOLVED_SOURCE" = "existing" ]; then
      SM_SOURCE=url
    else
      SM_SOURCE="$RESOLVED_SOURCE"
    fi
  else
    echo "  set submodule.$name.project to choose a project for submodule '$name'" >&2
    return 1
  fi
  validate_path_component "project name" "$SM_PROJECT"
}

# Creates <reposRoot>/<project>.git from <url> unless it exists. Sets
# SM_CREATED. Projects created here get no Beads database.
ensure_project_repo() {
  local project="$1" url="$2"
  local target="$REPO_DIR/${project}.git"
  SM_CREATED=false
  if [ -e "$target" ]; then
    if [ ! -d "$target" ] || [ "$(git --git-dir="$target" rev-parse --is-bare-repository 2>/dev/null)" != "true" ]; then
      echo "error: '$target' exists and is not a bare git repository" >&2
      return 1
    fi
    return 0
  fi
  clone_bare_repo "$url" "$target" >&2 || return 1
  SM_CREATED=true
  index_add_project "$project" "$url"
}

# Makes sure <sha> is present in <bare>, fetching from origin when it is not.
ensure_commit() {
  local bare="$1" sha="$2"
  git -C "$bare" cat-file -e "${sha}^{commit}" 2>/dev/null && return 0
  git -C "$bare" fetch --quiet origin >&2 || true
  git -C "$bare" cat-file -e "${sha}^{commit}" 2>/dev/null && return 0
  git -C "$bare" fetch --quiet origin "$sha" >&2 2>/dev/null || true
  git -C "$bare" cat-file -e "${sha}^{commit}" 2>/dev/null
}

# Keeps stock git commands away from submodule <name> of <wt>. The keys live in
# the superproject's common config, shared by all of its worktrees.
write_submodule_guards() {
  local wt="$1" name="$2" project="$3"
  git -C "$wt" config project.managedSubmodules true
  # With submodule.active set, `git submodule init` and `update --init` without
  # paths only touch active submodules, so they skip the ones below.
  if ! git -C "$wt" config --get-all submodule.active >/dev/null 2>&1; then
    git -C "$wt" config submodule.active "$SUBMODULE_NONE_PATHSPEC"
  fi
  git -C "$wt" config "submodule.$name.active" false
  # An explicit `git submodule init <path>` still activates it; update=none then
  # stops `git submodule update` from cloning it privately.
  git -C "$wt" config "submodule.$name.update" none
  git -C "$wt" config "submodule.$name.project" "$project"
}

# Prints the administrative directory of <bare> registered for <abs>.
admin_dir_for_path() {
  local bare="$1" abs="$2" dir recorded want
  want=$(canonical_path "$abs") || return 1
  for dir in "$bare"/worktrees/*/; do
    dir="${dir%/}"
    [ -f "$dir/gitdir" ] || continue
    recorded=$(head -n1 "$dir/gitdir")
    if [ "$(canonical_path "$(dirname "$recorded")" 2>/dev/null)" = "$want" ]; then
      printf "%s" "$dir"
      return 0
    fi
  done
  return 1
}

# Sets SM_STATE and SM_HEAD for the checkout at <abs>, expected to be a linked
# worktree of <bare>:
#   missing   absent or an empty directory
#   attached  a worktree of <bare>; the caller compares SM_HEAD to the gitlink
#   broken    the .git file does not resolve, but <bare> has it registered
#   foreign   anything else
classify_checkout() {
  local abs="$1" bare="$2" bare_canon="" common
  SM_STATE=foreign
  SM_HEAD=""
  if [ ! -e "$abs" ] && [ ! -L "$abs" ]; then
    SM_STATE=missing
    return 0
  fi
  if [ -L "$abs" ] || [ ! -d "$abs" ]; then
    return 0
  fi
  if [ -z "$(ls -A "$abs")" ]; then
    SM_STATE=missing
    return 0
  fi
  if [ -L "$abs/.git" ] || [ ! -f "$abs/.git" ]; then
    return 0
  fi
  if [ -d "$bare" ]; then
    bare_canon=$(canonical_dir "$bare") || bare_canon=""
  fi
  if common=$(git -C "$abs" rev-parse --path-format=absolute --git-common-dir 2>/dev/null); then
    common=$(canonical_dir "$common") || common=""
    if [ -n "$bare_canon" ] && [ "$common" = "$bare_canon" ]; then
      SM_HEAD=$(git -C "$abs" rev-parse --verify --quiet HEAD) || SM_HEAD=""
      SM_STATE=attached
    fi
    return 0
  fi
  if [ -n "$bare_canon" ] && admin_dir_for_path "$bare" "$abs" >/dev/null; then
    SM_STATE=broken
  fi
}

# Creates the checkout at <abs> as a detached worktree of <bare> at <sha>.
populate_checkout() {
  local bare="$1" abs="$2" sha="$3" admin
  local force_args=()
  mkdir -p "$(dirname "$abs")"
  if admin=$(admin_dir_for_path "$bare" "$abs"); then
    # A registration left behind by a checkout that no longer exists. Replacing
    # it only drops that registration's metadata; a locked one is kept.
    if [ -f "$admin/locked" ]; then
      echo "error: '$abs' is registered as a locked worktree of '$bare'; unlock or prune it first" >&2
      return 1
    fi
    force_args=(--force)
  fi
  git -C "$bare" worktree add --quiet --detach "${force_args[@]}" "$abs" "$sha" >&2
}

# Moves the attached checkout at <abs> to <sha> like `git submodule update`
# does: a non-forced detached checkout, which keeps local changes or refuses.
# A detached HEAD whose commits no ref contains is left alone.
move_checkout() {
  local abs="$1" sha="$2" head
  head=$(git -C "$abs" rev-parse HEAD)
  if ! git -C "$abs" symbolic-ref --quiet HEAD >/dev/null \
    && ! git -C "$abs" merge-base --is-ancestor "$head" "$sha" 2>/dev/null \
    && [ -z "$(git -C "$abs" for-each-ref --contains "$head" --count=1 --format=x)" ]; then
    echo "error: '$abs': detached HEAD ${head:0:12} has commits no ref contains; create a branch or reset it first" >&2
    return 1
  fi
  git -C "$abs" checkout --quiet --detach "$sha"
}

submodule_update_one() {
  local wt="$1" name="$2" path="$3" recursive="$4" display="$5"
  local abs="$wt/$path" sha url project bare was_active
  local actions=()

  validate_submodule_path "$path" || { SM_ERRORS=$((SM_ERRORS + 1)); return 1; }
  if ! sha=$(read_gitlink "$wt" "$path"); then
    echo "warning: $display: declared in .gitmodules but not recorded as a gitlink; skipped" >&2
    return 0
  fi
  url=$(submodule_url "$wt" "$name") || { SM_ERRORS=$((SM_ERRORS + 1)); return 1; }
  resolve_submodule_project "$wt" "$name" "$url" || { SM_ERRORS=$((SM_ERRORS + 1)); return 1; }
  project="$SM_PROJECT"
  bare="$REPO_DIR/${project}.git"

  was_active=$(git -C "$wt" config --type=bool --get "submodule.$name.active" 2>/dev/null || true)
  write_submodule_guards "$wt" "$name" "$project"
  if [ "$was_active" = "true" ]; then
    actions+=("deactivated for stock git")
  fi

  classify_checkout "$abs" "$bare"
  if [ "$SM_STATE" = broken ]; then
    git -C "$bare" worktree repair "$abs" >/dev/null 2>&1 || true
    classify_checkout "$abs" "$bare"
    if [ "$SM_STATE" = attached ]; then
      actions+=("repaired .git file")
    fi
  fi

  case "$SM_STATE" in
    missing)
      if ! ensure_project_repo "$project" "$url"; then
        sm_error "$display: could not create project '$project'"
        return 1
      fi
      if [ "$SM_CREATED" = true ]; then
        actions+=("created project")
      elif [ "${SM_FETCH:-false}" = true ]; then
        git -C "$bare" fetch --quiet --prune origin >&2 || true
      fi
      if ! ensure_commit "$bare" "$sha"; then
        sm_error "$display: commit ${sha:0:12} is not available from '$url'"
        return 1
      fi
      if ! populate_checkout "$bare" "$abs" "$sha"; then
        sm_error "$display: could not create the checkout"
        return 1
      fi
      actions+=("checked out ${sha:0:12}")
      ;;
    attached)
      if [ "${SM_FETCH:-false}" = true ]; then
        git -C "$bare" fetch --quiet --prune origin >&2 || true
      fi
      if [ "$SM_HEAD" = "$sha" ]; then
        actions+=("up to date")
      else
        if ! ensure_commit "$bare" "$sha"; then
          sm_error "$display: commit ${sha:0:12} is not available from '$url'"
          return 1
        fi
        if ! move_checkout "$abs" "$sha"; then
          sm_error "$display: left at ${SM_HEAD:0:12}"
          return 1
        fi
        actions+=("checked out ${sha:0:12}")
      fi
      ;;
    broken)
      sm_error "$display: .git file is broken and 'git worktree repair' could not fix it"
      return 1
      ;;
    *)
      sm_error "$display: populated by something other than a worktree of '$bare'; not touched"
      return 1
      ;;
  esac

  local summary="" action
  for action in "${actions[@]}"; do
    summary="${summary:+$summary, }$action"
  done
  echo "$display -> $project ($summary)"

  if [ "$recursive" = true ]; then
    submodule_update_tree "$abs" true "$display/"
  fi
}

# Runs submodule_update_one for the submodules of <wt>, or only <paths> when
# given. Failures are counted in SM_ERRORS.
submodule_update_tree() {
  local wt="$1" recursive="$2" prefix="$3"
  shift 3
  local name path wanted selected
  while IFS=$'\t' read -r -u 3 name path; do
    if [ $# -gt 0 ]; then
      selected=false
      for wanted in "$@"; do
        [ "$wanted" = "$path" ] && selected=true
      done
      [ "$selected" = true ] || continue
      SM_MATCHED+=("$path")
    fi
    submodule_update_one "$wt" "$name" "$path" "$recursive" "$prefix$path" || true
  done 3< <(list_submodules "$wt")
}

submodule_status_tree() {
  local wt="$1" recursive="$2" prefix="$3"
  shift 3
  local name path wanted selected sha url state active display
  while IFS=$'\t' read -r -u 3 name path; do
    if [ $# -gt 0 ]; then
      selected=false
      for wanted in "$@"; do
        [ "$wanted" = "$path" ] && selected=true
      done
      [ "$selected" = true ] || continue
      SM_MATCHED+=("$path")
    fi
    display="$prefix$path"
    validate_submodule_path "$path" || { SM_ERRORS=$((SM_ERRORS + 1)); continue; }
    sha=$(read_gitlink "$wt" "$path") || continue
    if ! url=$(submodule_url "$wt" "$name") || ! resolve_submodule_project "$wt" "$name" "$url"; then
      SM_ERRORS=$((SM_ERRORS + 1))
      printf "%-32s %-20s %-10s %-16s %-12s %s\n" "$display" "?" "?" "unresolved" "${sha:0:12}" "-"
      continue
    fi
    classify_checkout "$wt/$path" "$REPO_DIR/${SM_PROJECT}.git"
    state="$SM_STATE"
    if [ "$state" = attached ] && [ "$SM_HEAD" != "$sha" ]; then
      state=moved
    fi
    active=$(git -C "$wt" config --type=bool --get "submodule.$name.active" 2>/dev/null || true)
    if [ "$active" = "true" ]; then
      state="$state,active"
    fi
    if [ "$state" != attached ]; then
      SM_ERRORS=$((SM_ERRORS + 1))
    fi
    printf "%-32s %-20s %-10s %-16s %-12s %s\n" "$display" "$SM_PROJECT" "$SM_SOURCE" "$state" "${sha:0:12}" "${SM_HEAD:0:12}"
    if [ "$recursive" = true ] && [ "$SM_STATE" = attached ]; then
      submodule_status_tree "$wt/$path" true "$display/"
    fi
  done 3< <(list_submodules "$wt")
}

# Turns path arguments given relative to the current directory into paths
# relative to the top of the worktree. Sets SM_PATHS.
normalize_submodule_args() {
  local prefix arg
  prefix=$(git rev-parse --show-prefix)
  SM_PATHS=()
  for arg in "$@"; do
    while [ "${arg%/}" != "$arg" ]; do arg="${arg%/}"; done
    while [ "${arg#./}" != "$arg" ]; do arg="${arg#./}"; done
    if [ -z "$arg" ] || [ "$arg" = "." ]; then
      echo "error: name the submodule paths explicitly, or pass none to select all" >&2
      return 1
    fi
    SM_PATHS+=("$prefix$arg")
  done
}

require_superproject() {
  if ! SM_TOP=$(git rev-parse --show-toplevel 2>/dev/null) || [ -z "$SM_TOP" ]; then
    echo "error: not inside a git worktree" >&2
    return 1
  fi
}

report_unmatched_paths() {
  local wanted matched found
  for wanted in "$@"; do
    found=false
    for matched in "${SM_MATCHED[@]}"; do
      [ "$matched" = "$wanted" ] && found=true
    done
    if [ "$found" = false ]; then
      sm_error "'$wanted' is not a submodule path in .gitmodules"
    fi
  done
}

parse_submodule_tree_options() {
  local allow_fetch="$1"
  shift
  SM_RECURSIVE=false
  SM_FETCH=false
  SM_ARGS=()
  while [ $# -gt 0 ]; do
    case "$1" in
      --recursive)
        SM_RECURSIVE=true
        shift
        ;;
      --fetch)
        if [ "$allow_fetch" != true ]; then
          echo "error: unknown option '$1'" >&2
          return 1
        fi
        SM_FETCH=true
        shift
        ;;
      --)
        shift
        SM_ARGS+=("$@")
        break
        ;;
      -*)
        echo "error: unknown option '$1'" >&2
        return 1
        ;;
      *)
        SM_ARGS+=("$1")
        shift
        ;;
    esac
  done
}

cmd_submodule_status() {
  parse_submodule_tree_options false "$@" || return 1
  require_superproject || return 1
  normalize_submodule_args "${SM_ARGS[@]}" || return 1
  SM_ERRORS=0
  SM_MATCHED=()
  submodule_status_tree "$SM_TOP" "$SM_RECURSIVE" "" "${SM_PATHS[@]}"
  report_unmatched_paths "${SM_PATHS[@]}"
  [ "$SM_ERRORS" -eq 0 ]
}

cmd_submodule_update() {
  parse_submodule_tree_options true "$@" || return 1
  require_superproject || return 1
  normalize_submodule_args "${SM_ARGS[@]}" || return 1
  SM_ERRORS=0
  SM_MATCHED=()
  submodule_update_tree "$SM_TOP" "$SM_RECURSIVE" "" "${SM_PATHS[@]}"
  report_unmatched_paths "${SM_PATHS[@]}"
  if [ "$SM_ERRORS" -gt 0 ]; then
    echo "$SM_ERRORS submodule(s) need attention; see 'git project submodule status'" >&2
    return 1
  fi
}

# Attaches every submodule of a freshly created worktree, recursively.
attach_worktree_submodules() {
  local wt="$1"
  [ -f "$wt/.gitmodules" ] || return 0
  echo "Attaching submodules in '$wt'..."
  SM_ERRORS=0
  SM_FETCH=false
  SM_MATCHED=()
  submodule_update_tree "$wt" true ""
  if [ "$SM_ERRORS" -gt 0 ]; then
    echo "error: $SM_ERRORS submodule(s) were not attached; run 'git project submodule status --recursive' in '$wt'" >&2
    return 1
  fi
}

cmd_submodule_add() {
  local explicit_project="" name="" branch=""
  local positional_args=()
  while [ $# -gt 0 ]; do
    case "$1" in
      --project|--name|-b|--branch)
        if [ $# -lt 2 ] || [ -z "$2" ]; then
          echo "error: $1 requires a value" >&2
          return 1
        fi
        case "$1" in
          --project) explicit_project="$2" ;;
          --name) name="$2" ;;
          *) branch="$2" ;;
        esac
        shift 2
        ;;
      --)
        shift
        positional_args+=("$@")
        break
        ;;
      -*)
        echo "error: unknown option '$1'" >&2
        return 1
        ;;
      *)
        positional_args+=("$1")
        shift
        ;;
    esac
  done

  if [ ${#positional_args[@]} -ne 2 ] || [ -z "${positional_args[0]}" ] || [ -z "${positional_args[1]}" ]; then
    echo "error: submodule add requires <url> and <path>" >&2
    echo "usage: git project submodule add [--project <name>] [--name <name>] [-b <branch>] <url> <path>" >&2
    return 1
  fi

  require_superproject || return 1
  normalize_submodule_args "${positional_args[1]}" || return 1
  local given_url="${positional_args[0]}"
  local path="${SM_PATHS[0]}"
  validate_submodule_path "$path" || return 1
  name="${name:-$path}"
  local abs="$SM_TOP/$path"

  if git config -f "$SM_TOP/.gitmodules" --get "submodule.$name.path" >/dev/null 2>&1; then
    echo "error: submodule '$name' already exists in .gitmodules" >&2
    return 1
  fi
  if [ -n "$(git -C "$SM_TOP" ls-files -- ":(literal)$path")" ]; then
    echo "error: '$path' already exists in the index" >&2
    return 1
  fi
  if [ -e "$abs" ] && { [ ! -d "$abs" ] || [ -n "$(ls -A "$abs")" ]; }; then
    echo "error: '$abs' already exists and is not an empty directory" >&2
    return 1
  fi

  local url project
  url=$(absolute_submodule_url "$SM_TOP" "$given_url") || return 1
  if [ -n "$explicit_project" ]; then
    project="${explicit_project%.git}"
  elif resolve_project_for_url "$url"; then
    project="$RESOLVED_PROJECT"
  else
    echo "  rerun with --project <name> to choose a project" >&2
    return 1
  fi
  validate_path_component "project name" "$project"
  local bare="$REPO_DIR/${project}.git"

  ensure_project_repo "$project" "$url" || return 1
  if [ "$SM_CREATED" = false ]; then
    git -C "$bare" fetch --quiet origin >&2 2>/dev/null || true
  fi

  local sha=""
  if [ -n "$branch" ]; then
    sha=$(git -C "$bare" rev-parse --verify --quiet "refs/remotes/origin/${branch}^{commit}") || sha=""
    if [ -z "$sha" ]; then
      echo "error: branch '$branch' not found on origin of '$bare'" >&2
      return 1
    fi
  else
    sha=$(git -C "$bare" rev-parse --verify --quiet "refs/remotes/origin/HEAD^{commit}") \
      || sha=$(git -C "$bare" rev-parse --verify --quiet "HEAD^{commit}") \
      || sha=""
    if [ -z "$sha" ]; then
      echo "error: '$bare' has no commit to check out; pass -b <branch>" >&2
      return 1
    fi
  fi

  write_submodule_guards "$SM_TOP" "$name" "$project"
  populate_checkout "$bare" "$abs" "$sha" || return 1

  git config -f "$SM_TOP/.gitmodules" "submodule.$name.path" "$path"
  git config -f "$SM_TOP/.gitmodules" "submodule.$name.url" "$given_url"
  if [ -n "$branch" ]; then
    git config -f "$SM_TOP/.gitmodules" "submodule.$name.branch" "$branch"
  fi
  if [ -n "$explicit_project" ]; then
    git config -f "$SM_TOP/.gitmodules" "submodule.$name.project" "$project"
  fi
  git -C "$SM_TOP" add -- .gitmodules
  git -C "$SM_TOP" update-index --add --cacheinfo "160000,$sha,$path"
  echo "Added submodule '$path' -> $project at ${sha:0:12}."

  attach_worktree_submodules "$abs"
}

# Appends the git-project managed checkouts below <wt> to NESTED_CHECKOUTS,
# deepest first. Any populated submodule checkout that is not managed by
# git-project is recorded in FOREIGN_NESTED_CHECKOUTS.
collect_nested_checkouts() {
  local wt="$1" name path abs common git_dir
  while IFS=$'\t' read -r -u 3 name path; do
    validate_submodule_path "$path" 2>/dev/null || continue
    abs="$wt/$path"
    if [ ! -e "$abs/.git" ]; then
      continue
    fi
    if [ ! -f "$abs/.git" ] \
      || ! common=$(git -C "$abs" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) \
      || ! git_dir=$(git -C "$abs" rev-parse --path-format=absolute --git-dir 2>/dev/null); then
      FOREIGN_NESTED_CHECKOUTS+=("$abs")
      continue
    fi
    common=$(canonical_dir "$common") || { FOREIGN_NESTED_CHECKOUTS+=("$abs"); continue; }
    git_dir=$(canonical_dir "$git_dir") || { FOREIGN_NESTED_CHECKOUTS+=("$abs"); continue; }
    if [ "$git_dir" = "$common" ]; then
      FOREIGN_NESTED_CHECKOUTS+=("$abs")
      continue
    fi
    case "$common" in
      "$REPO_DIR_CANON"/*) ;;
      *)
        FOREIGN_NESTED_CHECKOUTS+=("$abs")
        continue
        ;;
    esac
    collect_nested_checkouts "$abs"
    NESTED_CHECKOUTS+=("$abs")
  done 3< <(list_submodules "$wt")
}

# Removes the worktree <wt> of <bare>. Managed submodule checkouts inside it are
# removed first through their own repositories, deepest first. Without <force>
# nothing is removed unless every one of them, and <wt> itself, is clean.
remove_worktree_tree() {
  local bare="$1" wt="$2" force="$3" nested common
  local force_flag=()
  [ "$force" = true ] && force_flag=(--force)

  NESTED_CHECKOUTS=()
  FOREIGN_NESTED_CHECKOUTS=()
  if [ -d "$wt" ]; then
    collect_nested_checkouts "$wt"
  fi

  if [ "$force" = false ] && [ ${#FOREIGN_NESTED_CHECKOUTS[@]} -gt 0 ]; then
    echo "error: '$wt' contains unmanaged submodule checkout(s); nothing was removed:" >&2
    for nested in "${FOREIGN_NESTED_CHECKOUTS[@]}"; do
      echo "  $nested" >&2
    done
    return 1
  fi

  if [ "$force" = false ] && [ ${#NESTED_CHECKOUTS[@]} -gt 0 ]; then
    for nested in "${NESTED_CHECKOUTS[@]}" "$wt"; do
      if [ -n "$(git -C "$nested" status --porcelain --ignore-submodules=all 2>/dev/null)" ]; then
        echo "error: '$nested' contains modified or untracked files; nothing was removed (use --force to discard them)" >&2
        return 1
      fi
    done
  fi

  for nested in "${NESTED_CHECKOUTS[@]}"; do
    common=$(git -C "$nested" rev-parse --path-format=absolute --git-common-dir)
    echo "Removing submodule checkout: '$nested'"
    git -C "$common" worktree remove "${force_flag[@]}" "$nested" || return 1
    # Restore the empty mount-point directory so the parent worktree does not
    # see the gitlink as deleted when git removes it.
    mkdir -p "$nested"
  done

  git -C "$bare" worktree remove "${force_flag[@]}" "$wt"
}

# Succeeds when <wt> is checked out as a submodule of another worktree.
is_nested_checkout() {
  local wt="$1" canon parent top rel
  [ -d "$wt" ] || return 1
  canon=$(canonical_dir "$wt") || return 1
  parent=$(dirname "$canon")
  top=$(git -C "$parent" rev-parse --show-toplevel 2>/dev/null) || return 1
  top=$(canonical_dir "$top") || return 1
  rel="${canon#"$top"/}"
  [ "$rel" != "$canon" ] || return 1
  read_gitlink "$top" "$rel" >/dev/null
}
