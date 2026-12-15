#!/usr/bin/env bash
set -euo pipefail

upstream_url="https://gitlab.com/cznic/b.git"
upstream_branch="master"
target_branch="master"
remote_name="upstream-mirror-source"
upstream_ref="refs/remotes/${remote_name}/${upstream_branch}"
state_file=".github/upstream-commit"

# Refuse to run on top of unrelated local edits.
if [[ -n "$(git status --porcelain)" ]]; then
  echo "The checkout is not clean; refusing to sync." >&2
  exit 1
fi

# Give merge commits created by this workflow a stable identity.
git config user.name "github-actions[bot]"
git config user.email "41898282+github-actions[bot]@users.noreply.github.com"

# Fetch only the upstream default branch, without forcing any local ref updates.
git remote remove "$remote_name" 2>/dev/null || true
git remote add "$remote_name" "$upstream_url"
git fetch --no-tags "$remote_name" "refs/heads/${upstream_branch}:${upstream_ref}"
upstream_tip="$(git rev-parse "$upstream_ref")"

# Fetch tags without force so an upstream tag rewrite makes the sync fail.
if ! git fetch "$remote_name" 'refs/tags/*:refs/tags/*'; then
  echo "Upstream tag fetch failed; a tag may have been rewritten. Refusing to sync." >&2
  exit 1
fi

# Fail rather than propagate tag deletions, since deleting release tags rewrites published history.
missing_upstream_tags="$(comm -13 \
  <(git ls-remote --tags "$remote_name" 'refs/tags/*' | awk '$2 !~ /\^\{\}$/ {print $2}' | sort -u) \
  <(git for-each-ref --format='%(refname)' refs/tags | sort))"
if [[ -n "$missing_upstream_tags" ]]; then
  echo "Upstream no longer has tag refs present in this mirror; refusing to sync:" >&2
  echo "$missing_upstream_tags" >&2
  exit 1
fi

# Refuse upstream content that could add GitHub configuration or Actions to this mirror.
if git ls-tree -r --name-only "$upstream_tip" | grep -E '^\.github(/|$)' >/dev/null; then
  echo "Upstream contains a .github path; refusing to import GitHub configuration from upstream." >&2
  exit 1
fi

# Read the upstream commit that this mirror most recently imported.
previous_tip=""
if [[ -f "$state_file" ]]; then
  previous_tip="$(tr -d '[:space:]' < "$state_file")"
  if [[ ! "$previous_tip" =~ ^[0-9a-f]{40}$ ]] || ! git cat-file -e "${previous_tip}^{commit}" 2>/dev/null; then
    echo "${state_file} does not contain a valid imported upstream commit." >&2
    exit 1
  fi
fi

# Confirm that the new upstream tip extends the previously imported upstream history.
needs_merge=false
if [[ -z "$previous_tip" ]]; then
  echo "No upstream sync state found; bootstrapping the mirror."
  needs_merge=true
elif [[ "$previous_tip" == "$upstream_tip" ]]; then
  echo "Upstream branch is already imported."
elif git merge-base --is-ancestor "$previous_tip" "$upstream_tip"; then
  needs_merge=true
else
  echo "Upstream master is not a descendant of the previously imported commit; refusing a history rewrite." >&2
  exit 1
fi

# Merge upstream history instead of rebasing so this mirror's history remains append-only.
if [[ "$needs_merge" == true ]]; then
  merge_args=(--no-commit --no-ff -X theirs)
  if [[ -z "$previous_tip" ]]; then
    merge_args+=(--allow-unrelated-histories)
  fi
  git merge "${merge_args[@]}" "$upstream_tip"
  printf '%s\n' "$upstream_tip" > "$state_file"
  git add "$state_file"
  git commit -m "sync upstream master at ${upstream_tip}"
fi

# Push branch updates without force; a non-fast-forward rejection fails the workflow.
git push origin "HEAD:refs/heads/${target_branch}"

# Push tags without force; deleted upstream tags are retained rather than rewriting the mirror.
if git show-ref --tags --quiet; then
  git push origin 'refs/tags/*:refs/tags/*'
fi
