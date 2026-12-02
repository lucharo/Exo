#!/usr/bin/env bash
# Opens a pull request that merges m1guelpf/Exo's newest release into this fork's main, once per
# release. When the merge conflicts, or the merge changes a workflow (which the workflow's token
# can't push), it fails saying why, so GitHub mails the repository's owner each morning until the
# release is merged by hand.
#
# The fork's version is the upstream one with its patch times 100 plus a build number, so
# upstream 0.2.2 is 0.2.201, 0.2.202, … here and upstream 0.2.3 becomes 0.2.301. Every release
# of the fork is then newer than the one before, which Exo's updater needs.
#
# Needs: git, gh (GH_TOKEN), cargo. Set DRY_RUN=1 to stop before anything is pushed or opened;
# UPSTREAM_TAG and UPSTREAM_URL stand in for upstream's latest release in a test.
set -euo pipefail

upstream_repo=${UPSTREAM_REPO:-m1guelpf/Exo}
base=${BASE_BRANCH:-main}

tag=${UPSTREAM_TAG:-$(gh release view --repo "$upstream_repo" --json tagName --jq .tagName)}
[[ $tag =~ ^v([0-9]+)\.([0-9]+)\.([0-9]+)$ ]] || { echo "Upstream's latest release $tag isn't vX.Y.Z" >&2; exit 1; }
version="${BASH_REMATCH[1]}.${BASH_REMATCH[2]}.$((BASH_REMATCH[3] * 100 + 1))"
branch="upstream-sync/$tag"

git fetch --quiet origin "$base"
git fetch --quiet --no-tags "${UPSTREAM_URL:-https://github.com/$upstream_repo.git}" "refs/tags/$tag:refs/upstream-sync/$tag"
commit=$(git rev-parse "refs/upstream-sync/$tag^{commit}")

if git merge-base --is-ancestor "$commit" "origin/$base"; then
  echo "$base already has upstream $tag"
  exit 0
fi
notes="https://github.com/$upstream_repo/releases/tag/$tag"
body="Merges [$tag]($notes) from $upstream_repo and sets the version to \`$version\`.

Before merging, read what changed upstream (\`git log $base..$branch\`) and run the tests: pull requests a workflow opens don't start CI, so push a commit or run CI by hand. Tag \`v$version\` on \`$base\` after the merge to release it."

open_pr() {
  gh pr create --base "$base" --head "$branch" --title "Merge upstream $tag" --body "$body"
}

# A pull request for this release already exists, or was closed on purpose; or its branch was
# pushed and the pull request never opened, so open it now.
state=$(gh pr list --head "$branch" --state all --json state --jq '.[0].state // empty')
if [ -n "$state" ]; then
  echo "The pull request for $tag is $state"
  exit 0
fi
if [ -n "$(git ls-remote --heads origin "$branch")" ]; then
  if [ -n "${DRY_RUN:-}" ]; then echo "Would open the missing pull request for $branch"; exit 0; fi
  open_pr
  exit 0
fi
by_hand() {
  echo "::error title=Merge upstream $tag by hand::$upstream_repo released $tag ($notes), and it can't be merged into $base automatically: $1 Merge $commit into a branch off $base, set the workspace version to $version, and open a pull request."
  exit 1
}

bot=(-c user.name="github-actions[bot]" -c user.email="41898299+github-actions[bot]@users.noreply.github.com")
git switch --quiet -C "$branch" "origin/$base"
if ! git "${bot[@]}" merge --no-ff --no-commit "$commit" >/dev/null; then
  # Upstream's version bump always meets this fork's own version. A file where the fork changed
  # nothing but its workspace version lines is taken from upstream, and the fork's version goes
  # back on below; any other change of the fork's there is a real conflict.
  merge_base=$(git merge-base "origin/$base" "$commit")
  version_at() { git show "$1:Cargo.toml" | sed -n '/^\[workspace.package\]/,/^\[/s/^version = "\(.*\)"$/\1/p' | head -1; }
  allowed=$(printf -- '-version = "%s"\n+version = "%s"\n' "$(version_at "$merge_base")" "$(version_at "origin/$base")")
  for file in Cargo.toml Cargo.lock; do
    git diff --name-only --diff-filter=U | grep -qx "$file" || continue
    others=$(git diff "$merge_base" "origin/$base" -- "$file" | grep -E '^[-+]' | grep -vE '^(---|\+\+\+) ' |
      grep -vxF -e "$allowed" || true)
    if [ -z "$others" ]; then
      git checkout --quiet --theirs -- "$file"
      git add "$file"
    fi
  done
  conflicts=$(git diff --name-only --diff-filter=U | sed 's/^/`/; s/$/`/' | paste -sd, - | sed 's/,/, /g')
  if [ -n "$conflicts" ]; then
    git merge --abort
    by_hand "the merge conflicts in $conflicts."
  fi
fi

python3 - "$version" <<'PY'
import pathlib, re, sys
path = pathlib.Path("Cargo.toml")
text = path.read_text()
section = text.index("[workspace.package]")
new, count = re.subn(r'(?m)^version = "[^"]*"$', f'version = "{sys.argv[1]}"', text[section:], count=1)
if count != 1:
    sys.exit("no version in [workspace.package]")
path.write_text(text[:section] + new)
PY
cargo update --workspace --quiet
git add Cargo.toml Cargo.lock
git "${bot[@]}" commit --quiet -m "Merge upstream $tag" -m "Sets the version to $version."

if git diff --name-only "origin/$base" HEAD | grep -q '^\.github/workflows/'; then
  by_hand "it changes a workflow, which this workflow's token can't push."
fi

if [ -n "${DRY_RUN:-}" ]; then
  echo "Would push $branch and open a pull request for $tag as $version"
  git log --oneline "origin/$base..HEAD"
  exit 0
fi
git push --quiet origin "$branch"
open_pr
