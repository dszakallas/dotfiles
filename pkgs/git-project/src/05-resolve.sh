# shellcheck shell=bash
# shellcheck disable=SC2154 # REPO_DIR is set in main
# shellcheck disable=SC2034 # RESOLVED_PROJECT and RESOLVED_SOURCE are read by callers

# Shared URL-to-project resolution used by clone, migrate, and submodule
# commands. Maps repository URLs to flat project names under <reposRoot>.

# Runs git config / ls-remote without picking up an unrelated repository's
# local .git/config when git-project is invoked from inside another repo.
git_global_config() {
  GIT_CEILING_DIRECTORIES="$(dirname "$REPO_DIR")" git -C "$REPO_DIR" "$@"
}

# Reduces a URL to a comparable key: insteadOf rewrites applied, scheme, user,
# port and a trailing .git dropped, host lowercased, and existing local paths
# canonicalized, so scp-style and URL-style spellings compare equal.
url_key() {
  local url host="" path canon
  url=$(git_global_config ls-remote --get-url "$1" 2>/dev/null) || url="$1"
  [ -n "$url" ] || url="$1"
  case "$url" in
    file://*)
      path="${url#file://}"
      ;;
    *://*)
      path="${url#*://}"
      path="${path#*@}"
      host="${path%%/*}"
      host="${host%%:*}"
      path="${path#*/}"
      ;;
    /*|./*|../*)
      path="$url"
      ;;
    *:*)
      path="${url#*@}"
      host="${path%%:*}"
      path="${path#*:}"
      ;;
    *)
      path="$url"
      ;;
  esac
  if [ -n "$host" ]; then
    while [ "${path#/}" != "$path" ]; do path="${path#/}"; done
  elif [ -d "$path" ]; then
    canon=$(canonical_dir "$path") && path="$canon"
  elif [ -d "${path}.git" ]; then
    canon=$(canonical_dir "${path}.git") && path="$canon"
  fi
  path="${path%/}"
  path="${path%.git}"
  printf "%s|%s" "$(printf "%s" "$host" | tr '[:upper:]' '[:lower:]')" "$path"
}

load_url_map() {
  [ "${RESOLVE_URL_MAP_LOADED:-false}" = true ] && return 0
  RESOLVE_URL_MAP_NAMES=()
  RESOLVE_URL_MAP_KEYS=()
  local entry key name url
  while IFS= read -r -d '' entry; do
    key="${entry%%$'\n'*}"
    url="${entry#*$'\n'}"
    [ -n "$url" ] || continue
    name="${key#project.}"
    name="${name%.url}"
    RESOLVE_URL_MAP_NAMES+=("$name")
    RESOLVE_URL_MAP_KEYS+=("$(url_key "$url")")
  done < <(git_global_config config --includes -z --get-regexp '^project\..+\.url$' 2>/dev/null || true)
  RESOLVE_URL_MAP_LOADED=true
}

load_project_index() {
  [ "${RESOLVE_INDEX_LOADED:-false}" = true ] && return 0
  RESOLVE_INDEX_NAMES=()
  RESOLVE_INDEX_KEYS=()
  local entry name url
  for entry in "$REPO_DIR"/*.git; do
    [ -d "$entry" ] || continue
    url=$(git --git-dir="$entry" config --get remote.origin.url 2>/dev/null) || continue
    name=$(basename "$entry")
    RESOLVE_INDEX_NAMES+=("${name%.git}")
    RESOLVE_INDEX_KEYS+=("$(url_key "$url")")
  done
  RESOLVE_INDEX_LOADED=true
}

index_add_project() {
  load_project_index
  RESOLVE_INDEX_NAMES+=("$1")
  RESOLVE_INDEX_KEYS+=("$(url_key "$2")")
}

# Resolves <url> to a project name. Precedence:
#   1. project.<name>.url in Git config (RESOLVED_SOURCE=url-map)
#   2. Unique existing <reposRoot>/*.git origin match (RESOLVED_SOURCE=existing)
#   3. URL basename via derive_project_name (RESOLVED_SOURCE=derived)
# Sets RESOLVED_PROJECT and RESOLVED_SOURCE, and validates RESOLVED_PROJECT.
resolve_project_for_url() {
  local url="$1" key i seen already
  local map_matches=() matches=()
  RESOLVED_PROJECT=""
  RESOLVED_SOURCE=""

  load_url_map
  key=$(url_key "$url")
  for i in "${!RESOLVE_URL_MAP_KEYS[@]}"; do
    if [ "${RESOLVE_URL_MAP_KEYS[$i]}" = "$key" ]; then
      already=false
      for seen in "${map_matches[@]}"; do
        [ "$seen" = "${RESOLVE_URL_MAP_NAMES[$i]}" ] && already=true
      done
      if [ "$already" = false ]; then
        map_matches+=("${RESOLVE_URL_MAP_NAMES[$i]}")
      fi
    fi
  done
  if [ ${#map_matches[@]} -gt 1 ]; then
    echo "error: url '$url' matches several project.<name>.url mappings: ${map_matches[*]}" >&2
    return 1
  fi
  if [ ${#map_matches[@]} -eq 1 ]; then
    RESOLVED_PROJECT="${map_matches[0]}"
    RESOLVED_SOURCE="url-map"
    validate_path_component "project name" "$RESOLVED_PROJECT"
    return
  fi

  load_project_index
  for i in "${!RESOLVE_INDEX_KEYS[@]}"; do
    if [ "${RESOLVE_INDEX_KEYS[$i]}" = "$key" ]; then
      matches+=("${RESOLVE_INDEX_NAMES[$i]}")
    fi
  done
  if [ ${#matches[@]} -gt 1 ]; then
    echo "error: url '$url' matches several projects: ${matches[*]}" >&2
    return 1
  fi
  if [ ${#matches[@]} -eq 1 ]; then
    RESOLVED_PROJECT="${matches[0]}"
    RESOLVED_SOURCE="existing"
    validate_path_component "project name" "$RESOLVED_PROJECT"
    return
  fi

  if ! RESOLVED_PROJECT=$(derive_project_name "$url"); then
    echo "error: cannot derive a project name from '$url'" >&2
    return 1
  fi
  RESOLVED_SOURCE="derived"
  validate_path_component "project name" "$RESOLVED_PROJECT" || return 1
  if [ -e "$REPO_DIR/${RESOLVED_PROJECT}.git" ]; then
    local other
    other=$(git --git-dir="$REPO_DIR/${RESOLVED_PROJECT}.git" config --get remote.origin.url 2>/dev/null || echo "<none>")
    echo "error: project '$RESOLVED_PROJECT' already exists with origin '$other', which does not match '$url'" >&2
    return 1
  fi
}
