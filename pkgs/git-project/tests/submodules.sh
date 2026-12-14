#!/usr/bin/env bash
set -euo pipefail

# Scenario tests for flat submodule management in git-project.
# Uses GIT_PROJECT_BIN if set, otherwise concatenates ../src/*.sh into a temp script.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
TMP_ROOT="$(mktemp -d)"
trap 'rm -rf "$TMP_ROOT"' EXIT

if [ -n "${GIT_PROJECT_BIN:-}" ]; then
  GP_BIN="$GIT_PROJECT_BIN"
else
  GP_BIN="$TMP_ROOT/git-project"
  {
    printf '#!/usr/bin/env bash\n'
    for f in "$SCRIPT_DIR"/../src/*.sh; do
      cat "$f"
      printf '\n'
    done
  } > "$GP_BIN"
  chmod +x "$GP_BIN"
fi

# Stub bd to record invocations so we can verify submodules never initialize Beads.
STUB_BIN="$TMP_ROOT/stub-bin"
mkdir -p "$STUB_BIN"
BD_LOG="$TMP_ROOT/bd.log"
cat > "$STUB_BIN/bd" <<EOF
#!/usr/bin/env bash
printf '%s | %s\n' "\${BEADS_DIR:-}" "\$*" >> "$BD_LOG"
mkdir -p "\${BEADS_DIR:-.beads}"
printf '{"stub":true}\n' > "\${BEADS_DIR:-.beads}/metadata.json"
EOF
chmod +x "$STUB_BIN/bd"
ln -s "$GP_BIN" "$STUB_BIN/git-project"

export PATH="$STUB_BIN:$PATH"
export GIT_CONFIG_GLOBAL="$TMP_ROOT/gitconfig"
export GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME="Test User"
export GIT_AUTHOR_EMAIL="test@example.com"
export GIT_COMMITTER_NAME="Test User"
export GIT_COMMITTER_EMAIL="test@example.com"

cat > "$GIT_CONFIG_GLOBAL" <<'EOF'
[protocol "file"]
	allow = always
[init]
	defaultBranch = main
[user]
	name = Test User
	email = test@example.com
EOF

export GIT_PROJECT_REPOS_ROOT="$TMP_ROOT/repos"
export GIT_PROJECT_WORKTREES_ROOT="$TMP_ROOT/worktrees"
mkdir -p "$GIT_PROJECT_REPOS_ROOT" "$GIT_PROJECT_WORKTREES_ROOT"

PASS=0
FAIL=0

fail() {
  echo "FAIL: $*" >&2
  FAIL=$((FAIL + 1))
  exit 1
}

assert_eq() {
  local got="$1" want="$2" msg="$3"
  if [ "$got" != "$want" ]; then
    fail "$msg (got='$got', want='$want')"
  fi
}

assert_contains() {
  local haystack="$1" needle="$2" msg="$3"
  case "$haystack" in
    *"$needle"*) ;;
    *) fail "$msg (expected '$needle' in '$haystack')" ;;
  esac
}

assert_exists() {
  [ -e "$1" ] || fail "expected path to exist: $1"
}

assert_not_exists() {
  [ ! -e "$1" ] || fail "expected path not to exist: $1"
}

section() {
  echo "==> $*"
  PASS=$((PASS + 1))
}

canonical() {
  (cd "$1" && pwd -P)
}

# Build upstream fixture repositories:
#   leaf   (commits: leaf1, leaf2; branch 'topic' with leaf-topic)
#   lib    (commits: lib1, lib2)
#   mid    (has submodule 'leaf')
#   relsub (referenced via relative URL '../relsub.git')
#   super  (has submodules 'mid', 'lib', 'rel' -> ../relsub.git)
UP="$TMP_ROOT/upstreams"
mkdir -p "$UP"

make_upstream() {
  local name="$1"
  git init -q "$UP/work-$name"
  echo "$name-1" > "$UP/work-$name/file.txt"
  git -C "$UP/work-$name" add file.txt
  git -C "$UP/work-$name" commit -q -m "$name-1"
  git clone -q --bare "$UP/work-$name" "$UP/$name.git"
  git -C "$UP/work-$name" remote add origin "$UP/$name.git"
}

make_upstream leaf
echo "leaf-2" > "$UP/work-leaf/file.txt"
git -C "$UP/work-leaf" commit -q -am "leaf-2"
git -C "$UP/work-leaf" push -q origin main
LEAF_SHA2="$(git -C "$UP/work-leaf" rev-parse HEAD)"
git -C "$UP/work-leaf" checkout -q -b topic
echo "leaf-topic" > "$UP/work-leaf/topic.txt"
git -C "$UP/work-leaf" add topic.txt
git -C "$UP/work-leaf" commit -q -m "leaf-topic"
git -C "$UP/work-leaf" push -q origin topic
LEAF_TOPIC_SHA="$(git -C "$UP/work-leaf" rev-parse HEAD)"
git -C "$UP/work-leaf" checkout -q main

make_upstream lib
echo "lib-2" > "$UP/work-lib/file.txt"
git -C "$UP/work-lib" commit -q -am "lib-2"
git -C "$UP/work-lib" push -q origin main
LIB_SHA2="$(git -C "$UP/work-lib" rev-parse HEAD)"
LIB_SHA1="$(git -C "$UP/work-lib" rev-parse HEAD~1)"

make_upstream relsub

make_upstream mid
git -C "$UP/work-mid" submodule -q add "$UP/leaf.git" leaf
git -C "$UP/work-mid" commit -q -m "add leaf"
git -C "$UP/work-mid" push -q origin main

make_upstream super
git -C "$UP/work-super" submodule -q add "$UP/mid.git" deps/mid
git -C "$UP/work-super" submodule -q add "$UP/lib.git" deps/lib
git -C "$UP/work-super" submodule -q add "$UP/relsub.git" deps/rel
# Rewrite rel URL to relative so relative resolution is exercised.
git -C "$UP/work-super" config -f .gitmodules submodule.deps/rel.url "../relsub.git"
git -C "$UP/work-super" add .gitmodules
git -C "$UP/work-super" commit -q -m "add submodules"
git -C "$UP/work-super" push -q origin main

# ------------------------------------------------------------------------------
section "1. Greenfield clone attaches nested submodules without initializing Beads"
: > "$BD_LOG"
git project clone "$UP/super.git" super >/dev/null

WT1="$GIT_PROJECT_WORKTREES_ROOT/super"
assert_exists "$GIT_PROJECT_REPOS_ROOT/super.git/.beads/metadata.json"
for sub in mid leaf lib relsub; do
  assert_exists "$GIT_PROJECT_REPOS_ROOT/$sub.git"
  assert_not_exists "$GIT_PROJECT_REPOS_ROOT/$sub.git/.beads"
done
# bd must have been called only for super
assert_eq "$(wc -l < "$BD_LOG" | tr -d ' ')" "1" "bd should only be called once (for super)"
assert_contains "$(cat "$BD_LOG")" "/super.git/.beads" "bd log should only reference super"

# Check every submodule checkout points into its own flat bare repo
assert_eq "$(canonical "$(git -C "$WT1/deps/mid" rev-parse --path-format=absolute --git-common-dir)")" \
          "$(canonical "$GIT_PROJECT_REPOS_ROOT/mid.git")" "mid common dir"
assert_eq "$(canonical "$(git -C "$WT1/deps/mid/leaf" rev-parse --path-format=absolute --git-common-dir)")" \
          "$(canonical "$GIT_PROJECT_REPOS_ROOT/leaf.git")" "leaf common dir"
assert_eq "$(git -C "$WT1/deps/mid/leaf" rev-parse HEAD)" "$LEAF_SHA2" "leaf HEAD at sha2"
assert_eq "$(canonical "$(git -C "$WT1/deps/lib" rev-parse --path-format=absolute --git-common-dir)")" \
          "$(canonical "$GIT_PROJECT_REPOS_ROOT/lib.git")" "lib common dir"
assert_eq "$(canonical "$(git -C "$WT1/deps/rel" rev-parse --path-format=absolute --git-common-dir)")" \
          "$(canonical "$GIT_PROJECT_REPOS_ROOT/relsub.git")" "relsub common dir"

# status --recursive exits 0
out="$(git -C "$WT1" project submodule status --recursive)"
assert_contains "$out" "deps/mid/leaf" "recursive status should list nested leaf"
assert_contains "$out" "attached" "status should show attached"

# ------------------------------------------------------------------------------
section "2. Second worktree shares bare repos; --no-submodules leaves dirs empty"
git project worktree add super wt2 origin/main >/dev/null
WT2="$GIT_PROJECT_WORKTREES_ROOT/wt2"
assert_eq "$(canonical "$(git -C "$WT2/deps/mid/leaf" rev-parse --path-format=absolute --git-common-dir)")" \
          "$(canonical "$GIT_PROJECT_REPOS_ROOT/leaf.git")" "wt2 leaf shares bare repo"
leaf_wts="$(git -C "$GIT_PROJECT_REPOS_ROOT/leaf.git" worktree list --porcelain | grep -c '^worktree ')"
assert_eq "$leaf_wts" "3" "leaf.git should list bare + 2 nested worktrees"

git project worktree add --no-submodules super wt-nosub origin/main >/dev/null
WT_NOSUB="$GIT_PROJECT_WORKTREES_ROOT/wt-nosub"
assert_eq "$(ls -A "$WT_NOSUB/deps/lib")" "" "--no-submodules should leave submodule empty"
if git -C "$WT_NOSUB" project submodule status >/dev/null 2>&1; then
  fail "status in unpopulated worktree must exit nonzero"
fi

# ------------------------------------------------------------------------------
section "3. Stock git guards prevent private clones and recursive .git corruption"
git -C "$WT_NOSUB" submodule update --init --recursive >/dev/null 2>&1 || true
assert_eq "$(ls -A "$WT_NOSUB/deps/lib")" "" "stock submodule update --init must not populate"
assert_not_exists "$GIT_PROJECT_REPOS_ROOT/super.git/modules"

before_gitfile="$(cat "$WT1/deps/lib/.git")"
git -C "$WT1" -c submodule.recurse=true checkout -q --detach HEAD
git -C "$WT1" -c submodule.recurse=true checkout -q main
git -C "$WT1" -c submodule.recurse=true reset -q --hard HEAD
assert_eq "$(cat "$WT1/deps/lib/.git")" "$before_gitfile" "recursive commands must not alter .git file"
git -C "$WT1" status --short >/dev/null
git -C "$WT1" diff --submodule=log >/dev/null

# ------------------------------------------------------------------------------
section "4. Gitlink bumps: clean, branch (detaches), dirty conflict, unreferenced detached commit"
# Bump lib back to LIB_SHA1 in super upstream and pull into WT1
git -C "$UP/work-super" update-index --cacheinfo "160000,$LIB_SHA1,deps/lib"
git -C "$UP/work-super" commit -q -m "pin lib to sha1"
git -C "$UP/work-super" push -q origin main

# Clean detached checkout moves
git -C "$WT1" pull -q origin main
assert_eq "$(git -C "$WT1/deps/lib" rev-parse HEAD)" "$LIB_SHA2" "lib still at sha2 before update"
git -C "$WT1" project submodule update >/dev/null
assert_eq "$(git -C "$WT1/deps/lib" rev-parse HEAD)" "$LIB_SHA1" "clean update moved lib to sha1"

# Checkout on a branch detaches and moves (requirement #2)
git -C "$WT2/deps/lib" checkout -q -b my-lib-branch "$LIB_SHA2"
git -C "$WT2" pull -q --ff-only origin main
git -C "$WT2" project submodule update >/dev/null
assert_eq "$(git -C "$WT2/deps/lib" rev-parse HEAD)" "$LIB_SHA1" "on-branch checkout should detach to sha1"
if git -C "$WT2/deps/lib" symbolic-ref --quiet HEAD >/dev/null; then
  fail "on-branch checkout should now be detached"
fi
# The branch itself still exists intact in the bare repo
assert_eq "$(git -C "$GIT_PROJECT_REPOS_ROOT/lib.git" rev-parse refs/heads/my-lib-branch)" "$LIB_SHA2" "branch ref preserved"

# Dirty conflicting edit is refused and preserved
git -C "$UP/work-super" update-index --cacheinfo "160000,$LIB_SHA2,deps/lib"
git -C "$UP/work-super" commit -q -m "pin lib back to sha2"
git -C "$UP/work-super" push -q origin main
git -C "$WT1" pull -q origin main
echo "local-wip" > "$WT1/deps/lib/file.txt"
if git -C "$WT1" project submodule update >/dev/null 2>&1; then
  fail "update must refuse conflicting dirty checkout"
fi
assert_eq "$(cat "$WT1/deps/lib/file.txt")" "local-wip" "dirty file must remain intact"
assert_eq "$(git -C "$WT1/deps/lib" rev-parse HEAD)" "$LIB_SHA1" "dirty checkout must stay at sha1"
git -C "$WT1/deps/lib" checkout -q -- file.txt

# Detached commit not reachable from any ref is refused and preserved
echo "orphan-commit" > "$WT1/deps/lib/orphan.txt"
git -C "$WT1/deps/lib" add orphan.txt
git -C "$WT1/deps/lib" commit -q -m "unreferenced local commit"
ORPHAN_SHA="$(git -C "$WT1/deps/lib" rev-parse HEAD)"
if git -C "$WT1" project submodule update >/dev/null 2>&1; then
  fail "update must refuse to orphan detached unreferenced commit"
fi
assert_eq "$(git -C "$WT1/deps/lib" rev-parse HEAD)" "$ORPHAN_SHA" "unreferenced commit must remain HEAD"
assert_exists "$WT1/deps/lib/orphan.txt"
# Once a branch points to it, update is allowed to detach away
git -C "$WT1/deps/lib" branch saved-orphan "$ORPHAN_SHA"
git -C "$WT1" project submodule update --fetch >/dev/null
assert_eq "$(git -C "$WT1/deps/lib" rev-parse HEAD)" "$LIB_SHA2" "once saved on a branch, update moves to sha2"

# ------------------------------------------------------------------------------
section "5. Guard drift healing and broken .git repair"
git -C "$WT1" submodule init deps/lib >/dev/null 2>&1
out="$(git -C "$WT1" project submodule status deps/lib || true)"
assert_contains "$out" "attached,active" "status must report active drift"
out="$(git -C "$WT1" project submodule update deps/lib)"
assert_contains "$out" "deactivated for stock git" "update must heal active drift"
git -C "$WT1" project submodule status deps/lib >/dev/null

# Simulate recursion-corrupted .git file
printf 'gitdir: ../../../repos/super.git/worktrees/super/modules/deps/lib\n' > "$WT1/deps/lib/.git"
echo "keep-me" > "$WT1/deps/lib/untracked.txt"
out="$(git -C "$WT1" project submodule status deps/lib || true)"
assert_contains "$out" "broken" "status must report broken .git file"
out="$(git -C "$WT1" project submodule update deps/lib)"
assert_contains "$out" "repaired .git file" "update must repair broken .git file"
assert_eq "$(cat "$WT1/deps/lib/untracked.txt")" "keep-me" "repair must keep untracked files"
rm "$WT1/deps/lib/untracked.txt"

# ------------------------------------------------------------------------------
section "6. Foreign (classic) submodule is never deleted or modified"
# Populate deps/lib in wt-nosub as a classic independent git clone with local state
rmdir "$WT_NOSUB/deps/lib"
git clone -q "$UP/lib.git" "$WT_NOSUB/deps/lib"
echo "precious-ignored" > "$WT_NOSUB/deps/lib/.ignored-secret"
echo ".ignored-secret" > "$WT_NOSUB/deps/lib/.git/info/exclude"
echo "precious-stash" > "$WT_NOSUB/deps/lib/file.txt"
git -C "$WT_NOSUB/deps/lib" stash push -q -m "keep-stash"
git -C "$WT_NOSUB/deps/lib" checkout -q -b local-only-branch
echo "local-commit" > "$WT_NOSUB/deps/lib/local.txt"
git -C "$WT_NOSUB/deps/lib" add local.txt
git -C "$WT_NOSUB/deps/lib" commit -q -m "local-only"
FOREIGN_HEAD="$(git -C "$WT_NOSUB/deps/lib" rev-parse HEAD)"

out="$(git -C "$WT_NOSUB" project submodule status deps/lib || true)"
assert_contains "$out" "foreign" "classic clone must be classified as foreign"
if git -C "$WT_NOSUB" project submodule update deps/lib >/dev/null 2>&1; then
  fail "update must fail on foreign checkout"
fi
# Verify every single piece of state survived untouched
assert_eq "$(git -C "$WT_NOSUB/deps/lib" rev-parse HEAD)" "$FOREIGN_HEAD" "foreign HEAD untouched"
assert_eq "$(cat "$WT_NOSUB/deps/lib/.ignored-secret")" "precious-ignored" "foreign ignored file untouched"
assert_eq "$(git -C "$WT_NOSUB/deps/lib" stash list | wc -l | tr -d ' ')" "1" "foreign stash untouched"
assert_exists "$WT_NOSUB/deps/lib/.git/HEAD"

# ------------------------------------------------------------------------------
section "7. Project resolution precedence (config > .gitmodules > URL match > derived) and collision"
make_upstream extra
make_upstream extra2
# Clone 'extra' under a custom project name 'renamed-extra' to test URL match
git project clone --no-worktree --no-beads "$UP/extra.git" renamed-extra >/dev/null
# Create an unrelated project named 'extra2' so derived basename collides
make_upstream other-origin
git project clone --no-worktree --no-beads "$UP/other-origin.git" extra2 >/dev/null

# Add a superproject for resolution tests
make_upstream res-sup
git -C "$UP/work-res-sup" submodule -q add "$UP/extra.git" m-url
git -C "$UP/work-res-sup" submodule -q add "$UP/extra2.git" m-gm
git -C "$UP/work-res-sup" config -f .gitmodules submodule.m-gm.project gm-custom
git -C "$UP/work-res-sup" submodule -q add "$UP/extra2.git" m-collide
git -C "$UP/work-res-sup" add .gitmodules
git -C "$UP/work-res-sup" commit -q -m "res setup"
git -C "$UP/work-res-sup" push -q origin main

git project clone --no-beads --no-submodules "$UP/res-sup.git" res-sup >/dev/null
RES_WT="$GIT_PROJECT_WORKTREES_ROOT/res-sup"

# m-url should resolve via URL match to renamed-extra
out="$(git -C "$RES_WT" project submodule status m-url || true)"
assert_contains "$out" "renamed-extra" "URL match should find renamed-extra"
assert_contains "$out" "url" "source should be url"

# m-gm should resolve via .gitmodules to gm-custom
out="$(git -C "$RES_WT" project submodule status m-gm || true)"
assert_contains "$out" "gm-custom" ".gitmodules override should resolve gm-custom"
assert_contains "$out" "gitmodules" "source should be gitmodules"

# Local config overrides .gitmodules
git -C "$RES_WT" config submodule.m-gm.project local-custom
out="$(git -C "$RES_WT" project submodule status m-gm || true)"
assert_contains "$out" "local-custom" "local config should override .gitmodules"
assert_contains "$out" "config" "source should be config"
git -C "$RES_WT" config --unset submodule.m-gm.project

# Global project.<name>.url mapping overrides URL match and derived basename,
# while .gitmodules still takes precedence over it
git config --global project.global-extra.url "file://$UP/extra"
out="$(git -C "$RES_WT" project submodule status m-url || true)"
assert_contains "$out" "global-extra" "global project.<name>.url should map extra"
assert_contains "$out" "url-map" "source should be url-map"

# .gitmodules still wins over global project.<name>.url
git config --global project.global-extra2.url "$UP/extra2.git"
out="$(git -C "$RES_WT" project submodule status m-gm || true)"
assert_contains "$out" "gm-custom" ".gitmodules should still beat global url-map"
assert_contains "$out" "gitmodules" "source should still be gitmodules"
# m-collide now resolves cleanly via global url-map instead of colliding
out="$(git -C "$RES_WT" project submodule status m-collide || true)"
assert_contains "$out" "global-extra2" "global url-map resolves m-collide"
assert_contains "$out" "url-map" "source should be url-map"

# Conflicting global mappings for the same URL fail cleanly
git config --global project.global-extra2-dup.url "$UP/extra2.git"
err="$(git -C "$RES_WT" project submodule status m-collide 2>&1 || true)"
assert_contains "$err" "matches several project.<name>.url mappings" "conflicting global url-maps must fail"
git config --global --unset-all project.global-extra.url
git config --global --unset-all project.global-extra2.url
git config --global --unset-all project.global-extra2-dup.url

# m-collide should fail cleanly mentioning both URLs once global map is removed
err="$(git -C "$RES_WT" project submodule status m-collide 2>&1 || true)"
assert_contains "$err" "already exists with origin" "basename collision should report conflict"
assert_contains "$err" "other-origin.git" "collision should show existing origin"
assert_contains "$err" "extra2.git" "collision should show submodule url"

# ------------------------------------------------------------------------------
section "8. git project submodule add"
make_upstream add-target
git -C "$UP/work-add-target" submodule -q add "$UP/leaf.git" nested-leaf
git -C "$UP/work-add-target" commit -q -m "with nested leaf"
git -C "$UP/work-add-target" push -q origin main

# Add into WT1 with custom --project and verify nested-leaf is auto-attached too
: > "$BD_LOG"
git -C "$WT1" project submodule add --project custom-added "$UP/add-target.git" deps/added >/dev/null
assert_eq "$(wc -l < "$BD_LOG" | tr -d ' ')" "0" "submodule add must never call bd"
assert_exists "$GIT_PROJECT_REPOS_ROOT/custom-added.git"
assert_not_exists "$GIT_PROJECT_REPOS_ROOT/custom-added.git/.beads"
assert_eq "$(git config -f "$WT1/.gitmodules" --get submodule.deps/added.project)" "custom-added" "explicit --project written to .gitmodules"
assert_eq "$(canonical "$(git -C "$WT1/deps/added/nested-leaf" rev-parse --path-format=absolute --git-common-dir)")" \
          "$(canonical "$GIT_PROJECT_REPOS_ROOT/leaf.git")" "nested submodule of added submodule auto-attached"
# Verify staged in index
assert_contains "$(git -C "$WT1" ls-files -s deps/added)" "160000 " "gitlink staged"

# Add with -b topic using existing leaf.git (reuses existing bare repo via URL match)
git -C "$WT1" project submodule add -b topic --name leaf-topic "$UP/leaf.git" deps/leaf-topic >/dev/null
assert_eq "$(git -C "$WT1/deps/leaf-topic" rev-parse HEAD)" "$LEAF_TOPIC_SHA" "-b topic checks out topic tip"
assert_eq "$(canonical "$(git -C "$WT1/deps/leaf-topic" rev-parse --path-format=absolute --git-common-dir)")" \
          "$(canonical "$GIT_PROJECT_REPOS_ROOT/leaf.git")" "reuses existing leaf.git"
git -C "$WT1" commit -q -m "commit added submodules"
git -C "$WT1" project submodule status --recursive >/dev/null

# ------------------------------------------------------------------------------
section "9. Lifecycle guards: delete and worktree remove"
# delete and delete --force of leaf must refuse while checked out inside super worktrees
if git project delete leaf >/dev/null 2>&1; then
  fail "delete leaf must refuse while checked out as submodule"
fi
err="$(git project delete --force leaf 2>&1 || true)"
assert_contains "$err" "checked out as a submodule" "delete --force must refuse nested checkouts"
assert_exists "$GIT_PROJECT_REPOS_ROOT/leaf.git"

# worktree remove refuses when a nested checkout is dirty, leaving everything intact
echo "untracked" > "$WT2/deps/mid/leaf/dirty.txt"
err="$(git project worktree remove super wt2 2>&1 || true)"
assert_contains "$err" "nothing was removed" "dirty nested checkout must block worktree remove"
assert_exists "$WT2/deps/mid/leaf/dirty.txt"
assert_exists "$WT2/deps/lib/.git"
assert_exists "$WT2/deps/mid/.git"
rm "$WT2/deps/mid/leaf/dirty.txt"

# worktree remove refuses when a foreign submodule is present
git -C "$WT_NOSUB" project submodule update deps/rel >/dev/null
err="$(git project worktree remove super wt-nosub 2>&1 || true)"
assert_contains "$err" "unmanaged submodule" "foreign submodule must block worktree remove"
assert_exists "$WT_NOSUB/deps/rel/.git"
assert_exists "$WT_NOSUB/deps/lib/.ignored-secret"

# Clean worktree remove removes nested checkouts deepest-first and removes parent worktree
git project worktree remove super wt2 >/dev/null
assert_not_exists "$WT2"
# Bare repos of submodules still exist and wt2's nested checkouts are unregistered
assert_exists "$GIT_PROJECT_REPOS_ROOT/leaf.git"
assert_exists "$GIT_PROJECT_REPOS_ROOT/mid.git"
if git -C "$GIT_PROJECT_REPOS_ROOT/leaf.git" worktree list | grep -q "/wt2/"; then
  fail "wt2 leaf checkout should be unregistered after worktree remove"
fi

# Stale registration recovery: rm -rf a worktree and recreate at the same path
git project worktree add super wt-stale origin/main >/dev/null
rm -rf "$GIT_PROJECT_WORKTREES_ROOT/wt-stale"
git -C "$GIT_PROJECT_REPOS_ROOT/super.git" worktree prune
git project worktree add super wt-stale >/dev/null
git -C "$GIT_PROJECT_WORKTREES_ROOT/wt-stale" project submodule status --recursive >/dev/null
# worktree remove --force removes dirty nested checkouts and parent worktree
echo "dirty-force" > "$GIT_PROJECT_WORKTREES_ROOT/wt-stale/deps/mid/leaf/dirty.txt"
git project worktree remove --force super wt-stale >/dev/null
assert_not_exists "$GIT_PROJECT_WORKTREES_ROOT/wt-stale"

# Clean up wt-nosub's foreign checkout so super can be deleted cleanly
rm -rf "$WT_NOSUB/deps/lib"
mkdir -p "$WT_NOSUB/deps/lib"
git project worktree remove super wt-nosub >/dev/null

# delete --force super removes WT1 (detaching nested checkouts cleanly) and super.git
git project delete --force super >/dev/null
assert_not_exists "$GIT_PROJECT_REPOS_ROOT/super.git"
assert_not_exists "$WT1"
# Now leaf has no worktrees and can be deleted
git project delete leaf >/dev/null
assert_not_exists "$GIT_PROJECT_REPOS_ROOT/leaf.git"

# ------------------------------------------------------------------------------
section "10. git project init on existing bare repo attaches submodules"
git project clone --no-worktree --no-beads "$UP/mid.git" mid-reinit >/dev/null
git project init --no-beads mid-reinit >/dev/null
assert_exists "$GIT_PROJECT_WORKTREES_ROOT/mid-reinit/leaf/file.txt"
git -C "$GIT_PROJECT_WORKTREES_ROOT/mid-reinit" project submodule status --recursive >/dev/null

# ------------------------------------------------------------------------------
section "11. Shared URL resolution across clone and migrate (and local config isolation)"
make_upstream auto-clone
make_upstream mapped-clone
make_upstream mapped-migrate

# clone <url> without <project-name> derives basename
git project clone --no-beads "$UP/auto-clone.git" >/dev/null
assert_exists "$GIT_PROJECT_REPOS_ROOT/auto-clone.git"
assert_exists "$GIT_PROJECT_WORKTREES_ROOT/auto-clone/file.txt"

# clone <url> again without <project-name> refuses duplicate bare repo
err="$(git project clone --no-beads "$UP/auto-clone.git" 2>&1 || true)"
assert_contains "$err" "already exists as project 'auto-clone'" "duplicate clone without name must refuse"

# clone <url> uses global project.<name>.url and ignores an unrelated repo's local config
git init -q "$TMP_ROOT/unrelated"
git -C "$TMP_ROOT/unrelated" config project.leaked-local.url "$UP/mapped-clone.git"
git config --global project.custom-cloned.url "file://$UP/mapped-clone"
(
  cd "$TMP_ROOT/unrelated"
  git project clone --no-beads "$UP/mapped-clone.git" >/dev/null
)
assert_exists "$GIT_PROJECT_REPOS_ROOT/custom-cloned.git"
assert_not_exists "$GIT_PROJECT_REPOS_ROOT/leaked-local.git"
git config --global --unset-all project.custom-cloned.url

# migrate uses global project.<name>.url (and refuses if already managed)
git clone -q "$UP/mapped-migrate.git" "$GIT_PROJECT_WORKTREES_ROOT/plain-mig"
git config --global project.custom-migrated.url "$UP/mapped-migrate.git"
git project migrate "$GIT_PROJECT_WORKTREES_ROOT/plain-mig" >/dev/null
assert_exists "$GIT_PROJECT_REPOS_ROOT/custom-migrated.git"
git config --global --unset-all project.custom-migrated.url

# migrate refuses when another clone of an already-managed origin is migrated without --project-name
git clone -q "$UP/mapped-migrate.git" "$GIT_PROJECT_WORKTREES_ROOT/plain-mig-dup"
err="$(git project migrate "$GIT_PROJECT_WORKTREES_ROOT/plain-mig-dup" 2>&1 || true)"
assert_contains "$err" "already managed as project 'custom-migrated'" "migrate must detect already-managed origin"

echo "ALL $PASS SCENARIOS PASSED ($FAIL failures)"
