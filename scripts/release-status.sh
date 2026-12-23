#!/bin/bash
# Where each app stands, for picking what to release (scripts/release.sh <App> <build>): its last
# release, its version on dev, its newest Dev build and whether that has reached main, and how many
# pull requests merged into dev since its release touch it (by scripts/ci-affected.py's map, as the
# release notes count them). Only reads: it fetches tags and changes nothing.
#
#   scripts/release-status.sh [App …]
set -euo pipefail
cd "$(dirname "$0")/.."

apps=()
for arg in "$@"; do
  case "$arg" in
    Yomu|Miru|Kiku|Hiku) apps+=("$arg") ;;
    *) echo "Unknown argument: $arg" >&2; exit 2 ;;
  esac
done
[ ${#apps[@]} -gt 0 ] || apps=(Yomu Miru Kiku Hiku)

fail() { echo "error: $*" >&2; exit 1; }
. scripts/app-version.sh
. scripts/build-tags.sh
. scripts/release-lib.sh

git fetch -q --tags origin main dev
dev_project=$(git show origin/dev:project.yml)

# The pull requests in a range, as "<number> <commit>", however they were merged (as release.sh reads them).
prs_in() {
  git log --format='%H %s' "$1" \
    | sed -nE 's/^([0-9a-f]+) Merge (pull request )?#([0-9]+)([^0-9].*)?$/\3 \1/p; t
               s/^([0-9a-f]+) .* \(#([0-9]+)\)$/\2 \1/p' | sort -t' ' -k1,1rn -u
}

for app in "${apps[@]}"; do
  name=$(tr '[:upper:]' '[:lower:]' <<<"$app")
  released=$(last_release "$app" origin/dev)
  dev_version=$(app_version "$app" <<<"$dev_project")
  echo "$app"
  echo "  released: ${released:-never}"
  if [ -n "$dev_version" ] && git rev-parse -q --verify "refs/tags/$(app_release_tag "$app" "$dev_version")" >/dev/null; then
    echo "  on dev:   $dev_version, already released: the version PR from that release hasn't merged"
  else
    echo "  on dev:   ${dev_version:-no $(app_version_key "$app")}"
  fi
  # The newest build with the app's own tag, or an older build-<number> (from before those tags).
  build_tag=$(git tag -l "$name-build-*" --sort=-v:refname | head -1)
  [ -n "$build_tag" ] || build_tag=$(git tag -l 'build-*' --sort=-v:refname | head -1)
  if [ -z "$build_tag" ]; then
    echo "  newest build: none"
  else
    build=${build_tag##*build-}
    commit=$(build_commit "$app" "$build")
    where="not on main yet"
    git merge-base --is-ancestor "$commit" origin/main && where="on main: scripts/release.sh $app $build"
    echo "  newest build: $build (${commit:0:7}, $where)"
  fi
  count=0
  while read -r pr pr_commit; do
    [ -n "$pr" ] || continue
    python3 -I scripts/ci-affected.py --base "$pr_commit^1" --head "$pr_commit" 2>/dev/null \
      | grep '^apps=' | grep -q "\"$app\"" && count=$((count + 1))
  done <<<"$(prs_in ${released:+"$released.."}origin/dev)"
  echo "  since the release: $count pull requests touch it"
done
