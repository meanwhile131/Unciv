#!/usr/bin/env bash
# Keep the Yandex Disk fork branch rebased on the newest upstream release and
# publish a matching "-yadisk" GitHub release (always marked as "Latest").
#
# Reuses an existing git checkout when run inside one, and only clones into a
# throwaway directory when there is none. The rebase itself happens in a
# `git worktree` sharing the same object store, so the repository is cloned at
# most once. Nothing in the caller's working tree or branches is touched.
#
# Usage:
#   GH_TOKEN=... .github/scripts/rebase-yadisk.sh [--dry-run]
#
# Environment overrides:
#   UPSTREAM_REPO  repository to follow           (default: yairm210/Unciv)
#   FORK_REPO      repository to publish to      (default: meanwhile131/Unciv)
#   YADISK_BRANCH  branch carrying the patch     (default: yadisk)
#   RELEASE_SUFFIX suffix appended to upstream tag (default: -yadisk)
#   DRY_RUN        log actions, change nothing   (default: 0)
set -euo pipefail

UPSTREAM_REPO="${UPSTREAM_REPO:-yairm210/Unciv}"
FORK_REPO="${FORK_REPO:-meanwhile131/Unciv}"
YADISK_BRANCH="${YADISK_BRANCH:-yadisk}"
RELEASE_SUFFIX="${RELEASE_SUFFIX:--yadisk}"
DRY_RUN="${DRY_RUN:-0}"
TMP_ROOT="${TMPDIR:-/tmp/opencode}"

if [[ "${1:-}" == "--dry-run" ]]; then
  DRY_RUN=1
fi

log() { printf '[rebase-yadisk] %s\n' "$*"; }
die() { printf '[rebase-yadisk] ERROR: %s\n' "$*" >&2; exit 1; }

command -v git >/dev/null || die "git is required"
command -v gh >/dev/null || die "GitHub CLI (gh) is required"
mkdir -p "$TMP_ROOT"

# Retry helper for flaky network operations.
retry() {
  local attempts=5 n=1
  until "$@"; do
    if (( n >= attempts )); then
      printf '[rebase-yadisk] ERROR: command failed after %s attempts: %s\n' "$n" "$*" >&2
      return 1
    fi
    printf '[rebase-yadisk] attempt %s failed, retrying: %s\n' "$n" "$*" >&2
    sleep 3
    n=$((n + 1))
  done
}

# Identity used for commits recreated by the rebase.
bot_name="${GIT_AUTHOR_NAME:-${GIT_COMMITTER_NAME:-yadisk automation}}"
bot_email="${GIT_AUTHOR_EMAIL:-${GIT_COMMITTER_EMAIL:-yadisk-automation@localhost}}"

scratch="$(mktemp -d "$TMP_ROOT/rebase-yadisk.XXXXXX")"
repo_root="$scratch/repo"

cleanup() {
  local status=$?
  if [[ -n "$work_tree" && -d "$work_tree" ]]; then
    git -C "$repo_root" worktree remove --force "$work_tree" 2>/dev/null || true
  fi
  git -C "$repo_root" worktree prune 2>/dev/null || true
  rm -rf "$scratch" 2>/dev/null || true
  exit "$status"
}
work_tree=""
trap cleanup EXIT

# --- 1. locate or clone a working repository ---------------------------------
if git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  repo_root="$(git rev-parse --show-toplevel)"
  log "Reusing existing checkout at $repo_root"
else
  log "Cloning https://github.com/$FORK_REPO.git"
  retry git clone --quiet "https://github.com/$FORK_REPO.git" "$repo_root"
fi

# --- 2. find or add remotes ---------------------------------------------------
normalize_remote() {
  local url="$1"
  url="${url#https://github.com/}"; url="${url#http://github.com/}"
  url="${url#git@github.com:}";   url="${url#git://github.com/}"
  url="${url%.git}"
  printf '%s\n' "$url"
}

find_remote() { # $1 = owner/name
  local want="$1" name url
  while read -r name url; do
    [[ -n "$name" ]] || continue
    if [[ "$(normalize_remote "$url")" == "$want" ]]; then printf '%s\n' "$name"; return 0; fi
  done < <(git -C "$repo_root" remote -v | awk '{print $1, $2}' | sort -u)
  return 1
}

if fork_remote="$(find_remote "$FORK_REPO")"; then
  log "Pushing to existing remote '$fork_remote' ($FORK_REPO)"
else
  fork_remote="yadisk-fork"
  git -C "$repo_root" remote add "$fork_remote" "https://github.com/$FORK_REPO.git"
  log "Added remote '$fork_remote' for $FORK_REPO"
fi

if upstream_remote="$(find_remote "$UPSTREAM_REPO")"; then
  log "Following existing upstream remote '$upstream_remote' ($UPSTREAM_REPO)"
else
  upstream_remote="yadisk-upstream"
  git -C "$repo_root" remote add "$upstream_remote" "https://github.com/$UPSTREAM_REPO.git"
  log "Added remote '$upstream_remote' for $UPSTREAM_REPO"
fi

# --- 3. which release are we aiming for? -------------------------------------
# Ask GitHub for the newest upstream release (not just any git tag).
upstream_tag="$(gh api "repos/$UPSTREAM_REPO/releases/latest" --jq .tag_name)"
[[ -n "$upstream_tag" ]] || die "Could not determine the latest $UPSTREAM_REPO release"
release_tag="${upstream_tag}${RELEASE_SUFFIX}"
log "Latest upstream release: $upstream_tag -> target release: $release_tag"

# --- 4. fetch exactly what we need (no tag-clobbering, no full tag mirror) ----
# Only this one tag is force-fetched, so unrelated local tags are left alone.
log "Fetching tag $upstream_tag from $upstream_remote"
retry git -C "$repo_root" fetch --quiet "$upstream_remote" \
  "+refs/tags/$upstream_tag:refs/tags/$upstream_tag" \
  || die "fetching tag $upstream_tag from $upstream_remote failed; aborting instead of publishing a stale tag"

log "Fetching '$YADISK_BRANCH' from $fork_remote"
retry git -C "$repo_root" fetch --quiet "$fork_remote" \
  "+refs/heads/$YADISK_BRANCH:refs/remotes/$fork_remote/$YADISK_BRANCH" \
  || die "fetching $fork_remote/$YADISK_BRANCH failed; aborting instead of publishing a stale tag"

# --- 5. already published? ----------------------------------------------------
if git -C "$repo_root" ls-remote --exit-code --tags "$fork_remote" "refs/tags/$release_tag" >/dev/null 2>&1; then
  already_tagged=1
  log "Tag $release_tag already exists on the fork"
else
  already_tagged=0
fi

if gh api "repos/$FORK_REPO/releases/tags/$release_tag" >/dev/null 2>&1; then
  already_released=1
  log "Release $release_tag already exists"
else
  already_released=0
  log "No release for $release_tag yet"
fi

if [[ "$already_tagged" == "1" && "$already_released" == "1" ]]; then
  log "Nothing to do - $release_tag is already published"
  exit 0
fi

# --- 6. rebase onto upstream in a shared worktree ----------------------------
commit=""
if [[ "$already_tagged" == "0" ]]; then
  work_tree="$(mktemp -d "$TMP_ROOT/rebase-yadisk-worktree.XXXXXX")"
  rmdir "$work_tree"
  git -C "$repo_root" worktree add --detach "$work_tree" "refs/remotes/$fork_remote/$YADISK_BRANCH" \
    || die "could not create worktree for $fork_remote/$YADISK_BRANCH"
  # Stay on a detached HEAD in the throwaway worktree: no local branch in the
  # caller's checkout is created, moved or rewritten.

  base_before="$(git -C "$work_tree" rev-parse HEAD)"
  log "Rebasing $YADISK_BRANCH onto $upstream_tag (was $base_before)"
  # Explicit identity: rebase creates commits and CI runners have no user.name/
  # user.email configured. Passed per-command; no repo config is modified.
  if ! git -C "$work_tree" \
        -c user.name="$bot_name" -c user.email="$bot_email" \
        rebase "$upstream_tag"; then
    git -C "$work_tree" rebase --abort 2>/dev/null || true
    die "rebase of $YADISK_BRANCH onto $upstream_tag failed (conflicts or missing identity); see output above. Nothing was pushed."
  fi
  # Rebased `buildAndDeploy.yml` can break the normal tagged-release build on
  # newer upstreams: duplicate `permissions` keys, and `check-version-tag`
  # would mark `X.Y.Z-yadisk` as a pre-release. Normalize it on this commit.
  deploy_wf="$work_tree/.github/workflows/buildAndDeploy.yml"
  if [[ -f "$deploy_wf" ]]; then
    if python3 "$(dirname "${BASH_SOURCE[0]}")/fix-build-and-deploy.py" "$deploy_wf"; then
      git -C "$work_tree" add .github/workflows/buildAndDeploy.yml
      if ! git -C "$work_tree" diff --cached --quiet; then
        git -C "$work_tree" -c user.name="$bot_name" -c user.email="$bot_email" \
          commit -q -m "Build normal tagged release with binaries for -yadisk tags" \
          -m "Single permissions:contents:write; -yadisk tags are full releases; prerelease=false; make_latest=true."
        log "Adjusted buildAndDeploy.yml for a normal -yadisk tagged release"
      fi
    else
      log "WARNING: could not normalize buildAndDeploy.yml; tagging anyway"
    fi
  fi
  commit="$(git -C "$work_tree" rev-parse HEAD)"

  if [[ "$base_before" != "$commit" ]]; then
    log "Updated $YADISK_BRANCH -> $commit"
    if [[ "$DRY_RUN" == "1" ]]; then
      log "DRY RUN: would force-push $YADISK_BRANCH"
    else
      retry git -C "$work_tree" push --force-with-lease "$fork_remote" "HEAD:refs/heads/$YADISK_BRANCH" \
        || die "pushing $YADISK_BRANCH to $FORK_REPO failed"
      log "Pushed $YADISK_BRANCH"
    fi
  else
    log "$YADISK_BRANCH is already based on $upstream_tag ($commit)"
  fi

  if [[ "$DRY_RUN" == "1" ]]; then
    log "DRY RUN: would create and push tag $release_tag at $commit"
  else
    # Push a tag straight at this commit; no local ref is created in the caller.
    retry git -C "$work_tree" push --quiet "$fork_remote" "$commit:refs/tags/$release_tag" \
      || die "pushing tag $release_tag to $FORK_REPO failed"
    log "Created and pushed tag $release_tag at $commit"
  fi
else
  # Tag exists but the release does not; publish it from the tagged commit.
  commit="$(git -C "$repo_root" rev-parse "$release_tag^{commit}")"
  log "Using existing tag $release_tag at $commit"
fi

# --- 7. publish release marked Latest -----------------------------------------
if [[ "$DRY_RUN" == "1" ]]; then
  log "DRY RUN: would create GitHub release $release_tag (marked Latest)"
  exit 0
fi

notes="$scratch/notes.md"
{
  echo "Automated rebase of the Yandex Disk fork onto [$upstream_tag](https://github.com/$UPSTREAM_REPO/releases/tag/$upstream_tag)."
  echo
  echo "Upstream release notes:"
  gh api "repos/$UPSTREAM_REPO/releases/tags/$upstream_tag" --jq '.body // "_No upstream notes._"'
} > "$notes"

# --latest marks every new fork release as GitHub "Latest" (not a pre-release)
# and automatically demotes the previously latest release.
gh release create "$release_tag" \
  --repo "$FORK_REPO" \
  --verify-tag \
  --latest \
  --title "$release_tag" \
  --notes-file "$notes" \
  || die "creating release $release_tag failed"
log "Published release $release_tag as Latest: https://github.com/$FORK_REPO/releases/tag/$release_tag"
