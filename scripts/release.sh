#!/bin/bash
# Releases one app's TestFlight build that's already in the Dev group: checks it, makes the app's
# Mac app for Homebrew, tags it <app>-<version> (miru-0.7.0), makes the GitHub pre-release with that
# app's notes and Mac app, updates its Homebrew cask and opens the PR that moves the app's version on
# dev to the next one. The other apps aren't touched. Nothing goes to TestFlight; the build goes to the
# main tester group by hand in App Store Connect.
#
#   scripts/release.sh <App> <build number>     e.g. scripts/release.sh Miru 202611201530
#   scripts/release.sh --check-only <App> <build number>   (the checks only)
#   scripts/release.sh --mac-only <App> <build number>     (the Homebrew part only, for a released build)
#
# The build's commit is the one tagged <app>-build-<number> by upload-dev.sh (a build from before
# those tags: build-<number>); the last release is the app's newest <app>-<version> tag, or v<version>
# from when the four apps released together (scripts/release-lib.sh). The notes list the pull requests
# since then that are the app's: those whose title names it ("Bug: Kiku, Yomu – …", "All apps – …"),
# and, for a title naming no app, those whose changes touch it by the pull-request checks' map
# (scripts/ci-affected.py); grouped like .github/release.yml. scripts/release-status.sh shows where each app stands.
#
# The Mac app for Homebrew is the build's notarized Mac app from upload-dev.sh (or, when it isn't on
# this Mac any more, the build's commit archived the same way), exported with Developer ID, notarized
# with the App Store Connect API key (scripts/asc-key.sh), stapled and zipped as <App>-<version>.zip.
# That needs Config/Signing.local.xcconfig and the team's Apple ID in Xcode, as for uploads. The tap
# is github.com/<owner>/homebrew-amatsubame, one cask per app.
#
# The checklist (README ▸ Releasing): on the build's commit, in a separate worktree,
# - all four apps build for iOS and macOS,
# - the package tests, the apps' unit tests (on an iPhone simulator; RELEASE_SIMULATOR=<udid> picks
#   one, never the Amatsubame ones or an iPhone Duo) and Kaku's tests pass, and for Miru its player UI
#   tests that need local media (scripts/make-test-media.sh's folder, or CI_PLAYER_MEDIA=<folder>;
#   the check stops at once if it's missing),
# - no open issue labelled "blocks release" is the app's (its title names the app, all apps or none),
# - the version fits what's in it: a release with features (PRs touching the app labelled idea or
#   enhancement) moves the middle number (0.3.0), a fix-only one the last (0.2.1),
# then you confirm the hand checks (every PR since the last release tried, a day or two in Dev).
# Every release checks all four apps, not just its own: they share the packages.
# Logs go to build.noindex/release/<app>-<version>/.
set -euo pipefail
cd "$(dirname "$0")/.."
root=$(pwd)

check_only=0
mac_only=0
case "${1:-}" in
  --check-only) check_only=1; shift ;;
  --mac-only) mac_only=1; shift ;;
esac
[ $# = 2 ] || { echo "usage: scripts/release.sh [--check-only | --mac-only] <App> <build number>" >&2; exit 2; }
app=$1
build=$2
case "$app" in
  Yomu|Miru|Kiku|Hiku) ;;
  *) echo "error: $app isn't one of Yomu, Miru, Kiku, Hiku." >&2; exit 2 ;;
esac
name=$(tr '[:upper:]' '[:lower:]' <<<"$app")
# App Store Connect drops leading zeros after a dot (the first builds were 20261114.0221).
if [[ "$build" == *.* ]]; then build="${build%%.*}.$(printf %04d "$((10#${build#*.}))")"; fi

fail() { echo "error: $*" >&2; exit 1; }
step() { echo "• $*"; }

git fetch -q --tags origin main dev
. scripts/build-tags.sh
. scripts/release-lib.sh

# Miru's player UI tests that need local media run in every Miru release check (the pull-request
# checks skip them when only shared code changed): stop now, before anything else, if the media is missing.
if [ "$app" = Miru ] && [ $mac_only = 0 ]; then
  media_dir=${CI_PLAYER_MEDIA:-$root/build.noindex/test-media}
  media_lines=$(player_media_env "$media_dir") || exit 1
  media_env=()
  while IFS= read -r line; do media_env+=("$line"); done <<<"$media_lines"
fi

commit=$(build_commit "$app" "$build")
git merge-base --is-ancestor "$commit" origin/main \
  || fail "build $build (${commit:0:7}) isn't on main. Releases come from main: bring dev over first (README ▸ Branches)."
# Each app's own version (scripts/app-version.sh).
. scripts/app-version.sh
project=$(git show "$commit:project.yml")
version=$(app_version "$app" <<<"$project")
if [ -z "$version" ]; then
  # Builds from before the apps had their own versions.
  version=$(sed -nE 's/^[[:space:]]*MARKETING_VERSION:[[:space:]]*"?([0-9.]+)"?.*/\1/p' <<<"$project" | head -1)
  [ -n "$version" ] || fail "no version for $app in project.yml at ${commit:0:7}."
fi
tag=$(app_release_tag "$app" "$version")
if [ $mac_only = 1 ]; then
  # A release from before per-app tags is v<version>.
  released=""
  for candidate in "$tag" "v$version"; do
    [ "$(git rev-parse -q --verify "refs/tags/$candidate^{commit}" || true)" = "$commit" ] && { released=$candidate; break; }
  done
  [ -n "$released" ] || fail "$tag isn't build $build's commit: --mac-only is for a build that's already released."
elif [ $check_only = 0 ]; then
  git rev-parse -q --verify "refs/tags/$tag" >/dev/null && fail "$tag is already tagged."
  git ls-remote --exit-code --tags origin "refs/tags/$tag" >/dev/null && fail "$tag is already on GitHub."
fi
echo "$app build $build is commit ${commit:0:7}, version $version."

logs="build.noindex/release/$name-$version"
mkdir -p "$logs"
failures=()
work=$(mktemp -d)
tree="$root/build.noindex/release-worktree"
trap 'rm -rf "$work"; git -C "$root" worktree remove --force "$tree" 2>/dev/null || true' EXIT

# The commit, checked out on its own (the gitignored signing file stays out until the Mac apps are
# archived: nothing else is signed).
make_worktree() {
  git worktree remove --force "$tree" 2>/dev/null || rm -rf "$tree"
  git worktree prune
  git worktree add -q --detach "$tree" "$commit"
  (cd "$tree" && xcodegen >/dev/null)
}

# A Developer ID copy of the app's Mac app, notarized, stapled and zipped into $mac_out: the Dev
# build's own (upload-dev.sh made it that way) when it's still on this Mac, else the build's commit
# archived and signed the same way (scripts/mac-developer-id.sh).
mac_out="$root/$logs/mac"
zip="$mac_out/$app-$version.zip"
mac_app() {
  step "Mac app for Homebrew"
  local local_config="$root/Config/Signing.local.xcconfig" log archive dev_copy
  [ -f "$local_config" ] || fail "Config/Signing.local.xcconfig is missing: it names the team that signs the Mac apps."
  team=$(sed -nE 's/^[[:space:]]*DEVELOPMENT_TEAM[[:space:]]*=[[:space:]]*([A-Z0-9]+).*/\1/p' "$local_config" | tail -1)
  [ -n "$team" ] || fail "no DEVELOPMENT_TEAM in Config/Signing.local.xcconfig."
  . scripts/asc-key.sh
  load_asc_key "$work"
  . scripts/mac-developer-id.sh
  rm -rf "$mac_out"
  mkdir -p "$mac_out"
  log="$mac_out/$app.log"
  dev_copy="$root/build.noindex/testflight/$build/$app-macOS"
  if [ -d "$dev_copy/$app.app" ] && xcrun stapler validate "$dev_copy/$app.app" >/dev/null 2>&1; then
    echo "  the Dev build's notarized copy"
    ditto "$dev_copy/$app.app" "$mac_out/$app/$app.app"
  else
    archive="$root/build.noindex/testflight/$build/$app-macOS.xcarchive"
    if [ ! -d "$archive" ]; then
      echo "  archiving (not built on this Mac in build $build)"
      archive="$mac_out/$app.xcarchive"
      cp "$local_config" "$tree/Config/"
      (cd "$tree" && xcodebuild archive -project Amatsubame.xcodeproj -scheme "$app" -configuration Release \
        -destination generic/platform=macOS -archivePath "$archive" -derivedDataPath "$root/build.noindex/release-archive" \
        CURRENT_PROJECT_VERSION="$build" AMATSUBAME_APP_GROUP=YES AMATSUBAME_ICLOUD="${AMATSUBAME_ICLOUD:-YES}" ARCHS=arm64 -allowProvisioningUpdates) >"$log" 2>&1 \
        || fail "archiving $app failed; see $log"
    fi
    echo "  exporting with Developer ID and notarizing"
    developer_id_app "$archive" "$mac_out/$app" "$log"
  fi
  ditto -c -k --keepParent "$mac_out/$app/$app.app" "$zip"
}

# Points the app's cask in the tap at this version's zip.
update_tap() {
  step "Homebrew tap"
  local repo tap cask sha
  . scripts/homebrew-casks.sh
  repo="$(gh repo view --json owner -q .owner.login)/homebrew-amatsubame"
  tap="$root/build.noindex/homebrew-tap"
  rm -rf "$tap"
  gh repo clone "$repo" "$tap" -- -q
  cask="$tap/Casks/$name.rb"
  [ -f "$cask" ] || fail "$repo has no Casks/$name.rb."
  sha=$(shasum -a 256 "$zip" | cut -d' ' -f1)
  sed -i '' -E "s/^(  version )\".*\"/\1\"$version\"/; s/^(  sha256 )\".*\"/\1\"$sha\"/" "$cask"
  check_casks "$tap"/Casks/*.rb
  if git -C "$tap" diff --quiet; then
    echo "  already at $version"
  else
    tap_git "$tap" commit -q -am "$app $version"
    git -C "$tap" push -q
    echo "  $repo: $name $version"
  fi
}

if [ $mac_only = 1 ]; then
  make_worktree
  mac_app
  gh release upload "$released" "$zip" --clobber
  update_tap
  exit 0
fi

make_worktree

# The pull requests since the app's last release that are the app's (pr_touches in
# scripts/release-lib.sh: the apps the title names, else ci-affected's map of what the PR changed, read
# with the release commit's layout), with their labels: those merged into dev
# as well as straight into main, but not the dev → main ones that brought them over. They're merged
# in three ways: GitHub's merge commit ("Merge pull request #1 from …"), one made by hand ("Merge #1:
# …"), and squashed ("… (#1)"); each one's own commit is compared with its first parent.
previous=$(last_release "$app" "$commit")
merged=$(git log --format='%H %s' ${previous:+"$previous.."}"$commit" \
  | sed -nE 's/^([0-9a-f]+) Merge (pull request )?#([0-9]+)([^0-9].*)?$/\3 \1/p; t
             s/^([0-9a-f]+) .* \(#([0-9]+)\)$/\2 \1/p' | sort -t' ' -k1,1rn -u)
prs=()
features=()
notes_input="$work/prs.tsv"
: >"$notes_input"
while read -r pr pr_commit; do
  [ -n "$pr" ] || continue
  # A commit's "(#1)" can name an issue.
  info=$(gh pr view "$pr" --json headRefName,title,labels -q '[.headRefName, .title, ([.labels[].name] | join(","))] | @tsv') \
    || { echo "  (#$pr can't be read as a pull request: left out)"; continue; }
  IFS=$'\t' read -r branch title labels <<<"$info"
  [ "$branch" = dev ] && continue
  pr_touches "$app" "$title" "$pr_commit" "$tree" || continue
  prs+=("$pr")
  printf '%s\t%s\t%s\n' "$pr" "$labels" "$title" >>"$notes_input"
  grep -qE '(^|,)(idea|enhancement)(,|$)' <<<"$labels" && features+=("#$pr")
done <<<"$merged"

step "Version"
IFS=. read -r major minor patch <<<"$version"
if [ ${#features[@]} -gt 0 ] && [ "${patch:-0}" != 0 ]; then
  echo "  $version is a fix-only number, but ${features[*]} added features: those release as $major.$((minor + 1)).0."
  echo "  Set $(app_version_key "$app") in project.yml$([ "$app" = Hiku ] && echo " and HikuExtension/Resources/manifest.json") on dev, bring it to main, then upload again."
  failures+=("version $version for a release with features")
else
  echo "  ok ($([ ${#features[@]} -gt 0 ] && echo "features: ${features[*]}" || echo "fixes only"))"
fi

step "Issues labelled \"blocks release\""
blocking=0
while IFS=$'\t' read -r issue title; do
  [ -n "$issue" ] || continue
  if blocks_app "$app" "$title"; then
    echo "  #$issue $title"; blocking=1
  else
    echo "  (#$issue $title: not $app's)"
  fi
done <<<"$(gh issue list --state open --label "blocks release" --json number,title -q '.[] | "\(.number)\t\(.title)"')"
[ $blocking = 0 ] || failures+=("open \"blocks release\" issues for $app")

derived="$root/build.noindex/release-derived"

step "Builds"
for checked in Yomu Miru Kiku Hiku; do
  for platform in iOS macOS; do
    log="$logs/build-$checked-$platform.log"
    extra=()
    [ "$platform" = macOS ] && extra=(ARCHS=arm64)
    if (cd "$tree" && xcodebuild build -project Amatsubame.xcodeproj -scheme "$checked" -configuration Release \
          -destination "generic/platform=$platform" -derivedDataPath "$derived" CODE_SIGNING_ALLOWED=NO \
          ${extra[@]+"${extra[@]}"}) >"$log" 2>&1; then
      echo "  $checked ($platform): ok"
    else
      echo "  $checked ($platform): FAILED ($log)"; failures+=("$checked doesn't build for $platform")
    fi
  done
done

step "Package tests"
for package in "$tree"/Packages/*; do
  [ -d "$package/Tests" ] || continue
  package_name=$(basename "$package")
  log="$logs/test-$package_name.log"
  if (cd "$package" && swift test --scratch-path "$root/build.noindex/release-packages/$package_name") >"$log" 2>&1; then
    echo "  $package_name: ok"
  else
    echo "  $package_name: FAILED ($log)"; failures+=("$package_name's tests")
  fi
done

step "App unit tests"
simulator=${RELEASE_SIMULATOR:-$(xcrun simctl list devices available -j | python3 -I -c '
import json, sys
devices = [d for runtime, ds in json.load(sys.stdin)["devices"].items() if "iOS" in runtime for d in ds]
spare = [d for d in devices if d["name"].startswith("iPhone") and "Duo" not in d["name"]]
spare.sort(key=lambda d: d["state"] != "Booted")
print(spare[0]["udid"] if spare else "")')}
if [ -z "$simulator" ]; then
  echo "  no spare iPhone simulator (set RELEASE_SIMULATOR)"; failures+=("app unit tests (no simulator)")
else
  for checked in Yomu Miru Kiku; do
    log="$logs/test-${checked}Tests.log"
    run_tests() {
      (cd "$tree" && xcodebuild test -project Amatsubame.xcodeproj -scheme "$checked" -destination "id=$simulator" \
        -derivedDataPath "$derived-tests" -only-testing:"${checked}Tests") >"$log" 2>&1
    }
    # The simulator sometimes can't launch the test host ("failed to launch"); that's worth one more try.
    if run_tests || { grep -q "Simulator device failed to launch" "$log" && run_tests; }; then
      echo "  ${checked}Tests: ok"
    else
      echo "  ${checked}Tests: FAILED ($log)"; failures+=("${checked}Tests")
    fi
  done
  if [ "$app" = Miru ]; then
    # Signed ad hoc and offline, as in scripts/ci.sh; a failed test gets one more try there too.
    log="$logs/test-MiruUITests-player-media.log"
    only=()
    while IFS= read -r line; do only+=("$line"); done < <(player_media_tests "$tree") || true
    if [ ${#only[@]} -gt 0 ] && (cd "$tree" && env "${media_env[@]}" TEST_RUNNER_UITEST_OFFLINE=1 xcodebuild test \
          -project Amatsubame.xcodeproj -scheme Miru -destination "id=$simulator" -derivedDataPath "$derived-tests" \
          -retry-tests-on-failure -test-iterations 2 "${only[@]}" CODE_SIGNING_ALLOWED=YES CODE_SIGN_IDENTITY=-) >"$log" 2>&1; then
      echo "  Miru's player media tests: ok"
    else
      echo "  Miru's player media tests: FAILED ($log)"; failures+=("Miru's player media tests")
    fi
  fi
fi

step "Kaku tests"
venv="$root/build.noindex/kaku-venv"
if [ ! -x "$venv/bin/python" ]; then
  python3 -m venv "$venv"
  # As in Server/kaku/Dockerfile, without the transcription parts the tests don't load.
  "$venv/bin/pip" install -q fastapi==0.128.8 "uvicorn==0.39.0" pydantic==2.13.5 pytest==8.4.2 httpx==0.28.1 \
    >"$logs/kaku-venv.log" 2>&1
fi
if (cd "$tree/Server/kaku" && "$venv/bin/python" -m pytest -q -p no:cacheprovider tests) >"$logs/test-kaku.log" 2>&1; then
  echo "  ok"
else
  echo "  FAILED ($logs/test-kaku.log)"; failures+=("Kaku's tests")
fi

if [ ${#failures[@]} -gt 0 ]; then
  echo
  echo "Not releasing $app build $build. What failed:"
  printf '  - %s\n' "${failures[@]}"
  exit 1
fi

step "Hand checks"
echo "  PRs touching $app merged since ${previous:-the start}:"
if [ ${#prs[@]} = 0 ]; then
  echo "    (none)"
else
  awk -F '\t' '{ print "    #" $1 " " $3 }' "$notes_input"
fi
minutes=$build; minutes=${minutes/./}
uploaded=$(date -j -u -f %Y%m%d%H%M "$minutes" +%s 2>/dev/null || echo 0)
hours=$(( ($(date +%s) - uploaded) / 3600 ))
echo "  Build $build was uploaded $hours hours ago."
[ $hours -ge 24 ] || echo "  (That's less than a day in the Dev group.)"
if [ $check_only = 1 ]; then
  echo "All automatic checks passed for $app build $build (version $version, $tag)."
  echo "  Its notes would be:"
  release_notes <"$notes_input" | sed 's/^/    /'
  exit 0
fi
read -r -p "Was every PR above checked by hand, and has build $build been in use in Dev for a day or two? [y/N] " answer
[[ "$answer" =~ ^[Yy] ]] || fail "not confirmed; nothing was tagged."

# Before tagging, so a failed notarization leaves nothing half released.
mac_app

step "Tagging $tag"
notes="$work/notes.md"
{
  echo "iPhone and iPad: TestFlight build $build. Mac: Homebrew only, brew install --cask $(gh repo view --json owner -q .owner.login)/amatsubame/$name."
  echo
  release_notes <"$notes_input"
} >"$notes"
git tag -a "$tag" -m "$app $version (TestFlight build $build)" "$commit"
git push -q origin "$tag"
gh release create "$tag" "$zip" --verify-tag --prerelease --title "$app $version" --notes-file "$notes"
update_tap

# The app's next version: the last number goes up, as if its next release only fixes things. The
# first feature touching it merged after that moves it to x.(y+1).0 (the version check above catches
# a forgotten one). Work merges into dev (README ▸ Branches), so that's where the version moves; main
# follows. Only this app's version moves (and, for Hiku, its Safari extension's copy).
next="$major.$minor.$(( ${patch:-0} + 1 ))"
key=$(app_version_key "$app")
dev_version=$(git show origin/dev:project.yml | app_version "$app")
[ -n "$dev_version" ] || fail "no $key in dev's project.yml; move $app to $next by hand."
if [ "$dev_version" != "$version" ]; then
  echo "$app is already at $dev_version on dev; no version PR needed."
else
  step "Moving $app to $next on dev"
  bump="$root/build.noindex/release-bump"
  git worktree remove --force "$bump" 2>/dev/null || rm -rf "$bump"
  git worktree add -q -b "$name-version-$next" "$bump" origin/dev
  (
    cd "$bump"
    sed -i '' -E "s/^([[:space:]]*$key:[[:space:]]*)\"$version\"/\1\"$next\"/" project.yml
    [ "$(app_version "$app" <project.yml)" = "$next" ] || fail "project.yml's $key didn't move to $next (only a quoted version is moved)."
    if [ "$app" = Hiku ]; then
      sed -i '' -E "s/^([[:space:]]*\"version\":[[:space:]]*)\"$version\"/\1\"$next\"/" HikuExtension/Resources/manifest.json
    fi
    git commit -q -am "$app version $next" -m "After releasing $tag (build $build)."
    git push -q -u origin "$name-version-$next"
    gh pr create --base dev --head "$name-version-$next" --label chore --title "Chore: $app – version $next" \
      --body "Moves $app on dev to $next after releasing $tag (TestFlight build $build), so every Dev build of it carries the version it would ship as. When a feature (idea or enhancement) touching $app merges, change it to $major.$((minor + 1)).0 instead."
  )
  git worktree remove --force "$bump"
fi

echo
echo "Released $tag: https://github.com/$(gh repo view --json nameWithOwner -q .nameWithOwner)/releases/tag/$tag"
echo "Now add build $build to the main tester group: App Store Connect ▸ $app ▸ TestFlight ▸ that group ▸ Builds ▸ +."
