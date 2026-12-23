#!/bin/bash
# Tests scripts/release-lib.sh offline, in a throwaway repository: which commit an app's Dev build
# came from (its own tag, an older build's build-<number>, or an error when the app wasn't in it),
# each app's last release (its own tag, or v<version> from before per-app releases), and the notes,
# grouped like .github/release.yml.
#
#   scripts/tests/release-lib-test.sh
set -euo pipefail
cd "$(dirname "$0")/../.."
repo=$(pwd)
fail() { echo "error: $*" >&2; exit 1; }
. scripts/build-tags.sh
. scripts/release-lib.sh

# Every label .github/release.yml names is one release_notes knows.
for label in $(sed -nE 's/^[[:space:]]*- ([a-z-]+)$/\1/p' .github/release.yml); do
  grep -q "\"[^\"]*\\b$label\\b" scripts/release-lib.sh || fail "release_notes doesn't know .github/release.yml's label $label"
done

work=$(mktemp -d "${TMPDIR:-/tmp}/release-lib-test.XXXXXX")
trap 'rm -rf "${work:?}"' EXIT
git init -q "$work/repo"
cd "$work/repo"
git config user.email test@example.com
git config user.name Test
git config commit.gpgsign false
git config tag.gpgsign false
commit() { git commit -q --allow-empty -m "$1"; git rev-parse HEAD; }

# An older build: build-<number> only.
old=$(commit old)
git tag build-202601010000 "$old"
git tag v0.4.0 "$old"
# A newer one with per-app tags, of Yomu and Miru only.
new=$(commit new)
git tag build-202602010000 "$new"
git tag yomu-build-202602010000 "$new"
git tag miru-build-202602010000 "$new"
git tag miru-0.5.0 "$new"
later=$(commit later)

[ "$(build_commit Miru 202602010000)" = "$new" ] || fail "build_commit Miru reads miru-build-<number>"
[ "$(build_commit Kiku 202601010000)" = "$old" ] || fail "build_commit falls back to build-<number> for an older build"
if out=$(build_commit Kiku 202602010000 2>&1); then fail "build_commit Kiku: Kiku wasn't in that build but got $out"; fi
grep -q "Kiku wasn't in build 202602010000" <<<"$out" || fail "build_commit Kiku's error: $out"
if out=$(build_commit Hiku 202603010000 2>&1); then fail "build_commit for a build that doesn't exist got $out"; fi
grep -q "no tag hiku-build-202603010000 or build-202603010000" <<<"$out" || fail "missing build's error: $out"

[ "$(app_release_tag Miru 0.7.0)" = miru-0.7.0 ] || fail "app_release_tag Miru: $(app_release_tag Miru 0.7.0)"
[ "$(last_release Miru "$later")" = miru-0.5.0 ] || fail "last_release Miru: $(last_release Miru "$later")"
[ "$(last_release Kiku "$later")" = v0.4.0 ] || fail "last_release Kiku falls back to v<version>: $(last_release Kiku "$later")"
[ "$(last_release Miru "$old")" = v0.4.0 ] || fail "last_release Miru before its own tag: $(last_release Miru "$old")"
[ "$(last_release Miru miru-build-202602010000)" = miru-0.5.0 ] || fail "last_release ignores build tags"
root=$(git commit-tree "$(git hash-object -t tree /dev/null)" -m root)
[ -z "$(last_release Miru "$root")" ] || fail "last_release before any release isn't empty"

cd "$repo"
notes=$(printf '%s\t%s\t%s\n' \
  12 bug "Bug: Miru – a fix" \
  13 chore "Chore: hidden" \
  14 "Player,idea" "FR: Miru – a feature" \
  15 "" "Untitled" \
  16 "bug,follow-up" "Bug: Miru – fix to unreleased work" \
  17 "perf,bug" "Perf: Miru – faster" | release_notes)
expected="## Features
- FR: Miru – a feature (#14)

## Fixes
- Bug: Miru – a fix (#12)
- Perf: Miru – faster (#17)

## Other
- Untitled (#15)"
[ "$notes" = "$expected" ] || fail "release_notes printed:
$notes"
[ -z "$(printf '13\tchore\tx\n' | release_notes)" ] || fail "release_notes with only left-out PRs isn't empty"

echo "release-lib: all passed"
