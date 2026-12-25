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

# release.sh sets the app's name, build, commit and tag once, before the checks, and uses them
# afterwards (the tap's cask, the notes, the version branch): no later loop may reuse those names.
for var in app build name commit tag; do
  count=$(grep -cE "^[[:space:]]*$var=" scripts/release.sh)
  [ "$count" = 1 ] || fail "release.sh assigns \$$var $count times; a later assignment replaces the app's"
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

# The apps a PR's title names: "All apps" is all four, the old names count, Kaku is no app, and a
# title naming none (or something unknown) says nothing, so the map decides.
apps_of() { title_apps "$1" | tr '\n' ' '; }
[ "$(apps_of "Bug: Miru – a fix")" = "Miru " ] || fail "title_apps one app: $(apps_of "Bug: Miru – a fix")"
[ "$(apps_of "Bug: Kiku, Yomu – sign-out")" = "Kiku Yomu " ] || fail "title_apps two apps: $(apps_of "Bug: Kiku, Yomu – sign-out")"
[ "$(apps_of "Bug: Yomu, Miru, Kiku – downloads")" = "Yomu Miru Kiku " ] || fail "title_apps three apps"
[ "$(apps_of "Batch: All apps – sixteen fixes")" = "Yomu Miru Kiku Hiku " ] || fail "title_apps All apps: $(apps_of "Batch: All apps – sixteen fixes")"
[ "$(apps_of "Bug: Player – old name")" = "Miru " ] || fail "title_apps Player"
[ "$(apps_of "FR: Reader and Extension – old names")" = "Yomu Hiku " ] || fail "title_apps Reader and Extension"
title_apps "Chore: Kaku – transcriber only" >/dev/null || fail "title_apps Kaku names an app section"
[ -z "$(apps_of "Chore: Kaku – transcriber only")" ] || fail "title_apps Kaku is no app"
if title_apps "Batch: ten approved fixes (#1, #2)" >/dev/null; then fail "title_apps without an app section said something"; fi
if title_apps "Bug: Mystery – unknown name" >/dev/null; then fail "title_apps with an unknown name said something"; fi
if title_apps "Dev uploads tag each app's build" >/dev/null; then fail "title_apps without a prefix said something"; fi

# pr_touches: the title when it names apps, else the map (stubbed here: it says Kiku and Miru).
map_apps() { echo Kiku; echo Miru; }
pr_touches Kiku "FR: Miru – a feature" c root && fail "pr_touches used the map for a title naming Miru"
pr_touches Miru "FR: Miru – a feature" c root || fail "pr_touches Miru for Miru's title"
pr_touches Hiku "Chore: All apps – x" c root || fail "pr_touches Hiku for All apps"
pr_touches Kiku "Batch: ten fixes" c root || fail "pr_touches uses the map for a title naming no app"
pr_touches Yomu "Batch: ten fixes" c root && fail "pr_touches Yomu: the map didn't name it"
pr_touches Kiku "Chore: Kaku – x" c root && fail "pr_touches counted a Kaku-only title for Kiku"

# blocks_app: a blocker naming apps stops only theirs; one naming none, or all apps, stops every one.
blocks_app Kiku "Bug: Miru – crash" && fail "blocks_app: a Miru blocker stopped Kiku"
blocks_app Miru "Bug: Miru – crash" || fail "blocks_app: a Miru blocker didn't stop Miru"
blocks_app Kiku "Bug: All apps – data loss" || fail "blocks_app: an All apps blocker didn't stop Kiku"
blocks_app Kiku "Something is broken" || fail "blocks_app: a blocker naming no app didn't stop Kiku"
blocks_app Kiku "Bug: Kaku – transcripts" && fail "blocks_app: a Kaku-only blocker stopped Kiku"

# player_media_env: all three files, or an error; player_media_tests: the classes reading the variables.
media="$work/media"; mkdir -p "$media"; touch "$media/video.mp4" "$media/chapters.mp4"
player_media_env "$media" >/dev/null 2>&1 && fail "player_media_env passed without english.srt"
touch "$media/english.srt"
[ "$(player_media_env "$media" | wc -l | tr -d ' ')" = 4 ] || fail "player_media_env didn't give the four variables"
player_media_env "$media" | grep -qx "TEST_RUNNER_UITEST_PLAYER_ENGLISH_FILE=$media/english.srt" ||
  fail "player_media_env: wrong English file"
fake="$work/tree"; mkdir -p "$fake/MiruUITests"
echo 'let v = environment["UITEST_PLAYER_VIDEO"]' > "$fake/MiruUITests/AUITests.swift"
echo 'let v = environment["UITEST_KIKU"]' > "$fake/MiruUITests/BUITests.swift"
[ "$(player_media_tests "$fake")" = "-only-testing:MiruUITests/AUITests" ] || fail "player_media_tests: $(player_media_tests "$fake")"
player_media_tests "$work/repo" >/dev/null 2>&1 && fail "player_media_tests passed with no Miru UI tests"
player_media_tests "$repo" | grep -qx -- "-only-testing:MiruUITests/PlayerOptionsUITests" ||
  fail "player_media_tests left out PlayerOptionsUITests"

echo "release-lib: all passed"
