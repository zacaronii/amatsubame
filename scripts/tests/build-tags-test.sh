#!/bin/bash
# Tests scripts/build-tags.sh offline, in a throwaway repository with a bare "origin": each app
# uploaded gets its own <app>-build-<number> tag on the commit, the build-<number> tag that
# release.sh still reads is made once per build, and both reach origin.
#
#   scripts/tests/build-tags-test.sh
set -euo pipefail
cd "$(dirname "$0")/../.."
fail() { echo "error: $*" >&2; exit 1; }
. scripts/build-tags.sh

work=$(mktemp -d "${TMPDIR:-/tmp}/build-tags-test.XXXXXX")
trap 'rm -rf "${work:?}"' EXIT
git init -q --bare "$work/origin.git"
git init -q "$work/repo"
cd "$work/repo"
git config user.email test@example.com
git config user.name Test
git config commit.gpgsign false
git config tag.gpgsign false
git remote add origin "$work/origin.git"
git commit -q --allow-empty -m one
commit=$(git rev-parse HEAD)

[ "$(app_build_tag Miru 202601010000)" = miru-build-202601010000 ] || fail "app_build_tag Miru: $(app_build_tag Miru 202601010000)"
[ "$(app_build_tag KIKU 202601010000)" = kiku-build-202601010000 ] || fail "app_build_tag lowercases the app"

tag_app_build Yomu 202601010000 "$commit"
tag_app_build Kiku 202601010000 "$commit"

expected=$'build-202601010000\nkiku-build-202601010000\nyomu-build-202601010000'
[ "$(git tag -l | sort)" = "$expected" ] || fail "local tags: $(git tag -l | tr '\n' ' ')"
[ "$(git ls-remote --tags origin | sed 's|.*refs/tags/||' | sort)" = "$expected" ] \
  || fail "origin's tags: $(git ls-remote --tags origin | sed 's|.*refs/tags/||' | tr '\n' ' ')"
for tag in $expected; do
  [ "$(git rev-parse "$tag^{commit}")" = "$commit" ] || fail "$tag isn't on the build's commit"
done

# Another build on a later commit: its own tags, the first build's left alone.
git commit -q --allow-empty -m two
later=$(git rev-parse HEAD)
tag_app_build Miru 202601020000 "$later"
[ "$(git rev-parse miru-build-202601020000^{commit})" = "$later" ] || fail "miru-build-202601020000 isn't on its commit"
[ "$(git rev-parse build-202601020000^{commit})" = "$later" ] || fail "build-202601020000 isn't on its commit"
[ "$(git rev-parse build-202601010000^{commit})" = "$commit" ] || fail "the first build's tag moved"
git ls-remote --exit-code --tags origin miru-build-202601020000 >/dev/null || fail "miru-build-202601020000 wasn't pushed"

echo "build-tags: all passed"
