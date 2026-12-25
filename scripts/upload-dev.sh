#!/bin/bash
# Archives the four apps for iOS and macOS from the current commit. The iOS builds go to App Store
# Connect, where the TestFlight "Dev" group gets them; the Mac apps go to Homebrew only, as the dev
# casks (yomu@dev, miru@dev, kiku@dev, hiku@dev) in the tap. Releases reuse these builds
# (scripts/release.sh). Dev builds come from the dev branch (README ▸ Branches); a build from
# anywhere else says so.
#
#   scripts/upload-dev.sh [--no-upload] [--ios-only] [App ...]
#   scripts/upload-dev.sh --homebrew-only <build> [--no-upload] [App ...]
#
# Apps default to Yomu Miru Kiku Hiku. Each is archived into build.noindex/testflight/<build>/. The
# iOS app is exported for the App Store and uploaded. The Mac app is exported with Developer ID,
# notarized and stapled (scripts/mac-developer-id.sh), zipped, and once every app is done the zips
# replace the ones on the tap's rolling "dev" release and the dev casks point at them.
# --no-upload stops after the exports (the Mac apps aren't notarized then). --ios-only leaves the Mac
# out: nothing is notarized and the tap isn't touched, so the @dev casks stay on the last full build
# (a backup or test build for TestFlight only; docs/AETHER_PLAN.md).
# --homebrew-only <build> builds nothing: it publishes an uploaded build's Mac apps from the zips kept
# in build.noindex/testflight/<build>/ (when the tap step stopped). Each app needs its tag
# <app>-build-<build>; its zip must hold that app at its version in project.yml at the build's commit
# and that build number, notarized and stapled, or nothing goes to the tap; an app whose @dev cask
# already has a newer build stops it too (it would roll the cask back). With --no-upload it only
# checks them.
#
# All the apps get one build number, the upload time (YYYYMMDDHHMM, UTC): it only ever goes up.
# As each app's upload goes through, the tag <app>-build-<number> (miru-build-202612231400) is pushed
# on the commit, so scripts/release.sh <App> <number> can find what that app's build came from; the
# first one also pushes build-<number>, which marks the build (scripts/build-tags.sh).
#
# Needs, besides a clean checkout:
# - Config/Signing.local.xcconfig with DEVELOPMENT_TEAM (a paid team) and AMATSUBAME_APP_GROUP = YES. The
#   builds also get iCloud (Stats across devices); AMATSUBAME_ICLOUD=NO in the environment leaves it out.
# - That team's Apple ID signed in to Xcode (Settings ▸ Accounts): signing goes through it, since an
#   App Manager API key can't manage certificates and profiles. Developer ID signing needs the
#   team's Developer ID Application certificate, which Xcode makes the first time.
# - For uploading, an App Store Connect API key (App Manager) in the login keychain (scripts/asc-key.sh);
#   notarizing uses it too.
# - gh signed in with push access to the tap (github.com/<owner>/homebrew-amatsubame).
set -euo pipefail
cd "$(dirname "$0")/.."

upload=1
platforms=(iOS macOS)
apps=()
homebrew_only=""
while [ $# -gt 0 ]; do
  case "$1" in
    --no-upload) upload=0 ;;
    --ios-only) platforms=(iOS) ;;
    --homebrew-only)
      [ $# -ge 2 ] || { echo "--homebrew-only needs a build number" >&2; exit 2; }
      homebrew_only=$2; shift ;;
    Yomu|Miru|Kiku|Hiku) apps+=("$1") ;;
    *) echo "Unknown argument: $1" >&2; exit 2 ;;
  esac
  shift
done
[ ${#apps[@]} -gt 0 ] || apps=(Yomu Miru Kiku Hiku)

fail() { echo "error: $*" >&2; exit 1; }

. scripts/app-version.sh
. scripts/build-tags.sh
. scripts/homebrew-casks.sh

# The Mac apps' zips go on one release in the tap, tagged "dev": a Dev build of an app replaces that
# app's zip and its @dev cask, and leaves the other apps' alone. The app repo's own releases stay the
# versions, and nothing old piles up.
owner=$(gh repo view --json owner -q .owner.login)
tap_repo="$owner/homebrew-amatsubame"

# mac_version <App>: the app's version at the build's commit (what its zip is named after).
mac_version() { git show "$commit:project.yml" | app_version "$1"; }

# The zips onto the dev release (replacing those apps' older ones), then the casks.
publish_mac() {
  local tap="$work/tap" app version zip old
  echo "• Homebrew: $tap_repo dev casks"
  gh repo clone "$tap_repo" "$tap" -- -q
  gh release view dev -R "$tap_repo" >/dev/null 2>&1 \
    || gh release create dev -R "$tap_repo" --prerelease --title "Dev builds" \
      --notes "Each Mac app's latest Dev build, for the @dev casks: brew install --cask $tap_repo/kiku@dev (or yomu, miru, hiku). A Dev build of an app replaces only that app's zip." >/dev/null
  for app in "${mac_apps[@]}"; do
    version=$(mac_version "$app")
    zip="$out/$app-$version-$build.zip"
    gh release upload dev "$zip" -R "$tap_repo" --clobber
    for old in $(gh release view dev -R "$tap_repo" --json assets -q '.assets[].name' | grep "^$app-" | grep -vx "$(basename "$zip")" || true); do
      gh release delete-asset dev "$old" -R "$tap_repo" --yes
    done
    write_dev_cask "$app" "$tap" "$zip" "$version"
  done
  check_casks "$tap"/Casks/*.rb
  git -C "$tap" add Casks
  tap_git "$tap" commit -q -m "Dev build $build: ${mac_apps[*]}"
  git -C "$tap" push -q
}

# check_mac_zip <App> <zip> <version>: the zip holds <App>.app at <version> and $build, stapled, and
# Gatekeeper takes it as a notarized Developer ID app.
check_mac_zip() {
  local app=$1 zip=$2 version=$3 dir="$work/check-$1" plist got
  mkdir -p "$dir"
  ditto -x -k "$zip" "$dir" || fail "couldn't unzip $zip."
  [ -d "$dir/$app.app" ] || fail "$zip has no $app.app."
  plist="$dir/$app.app/Contents/Info.plist"
  got=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$plist")
  [ "$got" = "$version" ] || fail "$app.app in $zip is version $got, not $version."
  got=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$plist")
  [ "$got" = "$build" ] || fail "$app.app in $zip is build $got, not $build."
  xcrun stapler validate "$dir/$app.app" >/dev/null 2>&1 || fail "$app.app in $zip has no stapled notarization ticket."
  spctl --assess --type execute -vv "$dir/$app.app" 2>&1 | grep -q 'source=Notarized Developer ID' \
    || fail "Gatekeeper doesn't take $app.app in $zip as a notarized Developer ID app."
  echo "• $app (macOS): $version ($build), notarized and stapled"
}

if [ -n "$homebrew_only" ]; then
  build=$homebrew_only
  [[ $build =~ ^[0-9]{12}$ ]] || fail "--homebrew-only takes a build number (YYYYMMDDHHMM), not $build."
  git fetch -q origin --tags
  commit=$(git rev-parse -q --verify "refs/tags/build-$build^{commit}") || fail "no tag build-$build: was build $build uploaded?"
  out="build.noindex/testflight/$build"
  work=$(mktemp -d)
  trap 'rm -rf "${work:?}"' EXIT
  echo "Build $build (commit ${commit:0:7}): Homebrew only, $([ $upload = 1 ] && echo publishing || echo "checking, not publishing")"
  mac_apps=()
  for app in "${apps[@]}"; do
    git rev-parse -q --verify "refs/tags/$(app_build_tag "$app" "$build")" >/dev/null \
      || fail "$app wasn't in build $build (no tag $(app_build_tag "$app" "$build")); name the apps that were."
    name=$(tr '[:upper:]' '[:lower:]' <<<"$app")
    dev_cask=$(gh api -H 'Accept: application/vnd.github.raw' "repos/$tap_repo/contents/Casks/$name@dev.rb" 2>&1) \
      || { grep -q 'HTTP 404' <<<"$dev_cask" || fail "couldn't read $name@dev.rb in $tap_repo: $dev_cask"; dev_cask=""; }
    check_dev_cask_build "$name" "$build" <<<"$dev_cask"
    version=$(mac_version "$app")
    [ -n "$version" ] || fail "no version for $app in project.yml at ${commit:0:7}."
    zip="$out/$app-$version-$build.zip"
    [ -f "$zip" ] || fail "no $zip: build $build's Mac app isn't on this Mac."
    check_mac_zip "$app" "$zip" "$version"
    mac_apps+=("$app")
  done
  if [ $upload = 1 ]; then
    publish_mac
    echo "Done: build $build's Mac apps are on Homebrew as $(tr '[:upper:]' '[:lower:]' <<<"${mac_apps[*]/%/@dev}")."
  else
    echo "Done: the zips check out; nothing was published."
  fi
  exit 0
fi

# Only committed work, and never local-only commits (the demo fill-in).
[ -z "$(git status --porcelain)" ] || fail "the working tree has changes; commit or stash them first."
git fetch -q origin main dev
if git log --format=%B "origin/dev..HEAD" | grep -q "LOCAL ONLY"; then
  fail "this branch has LOCAL ONLY commits."
fi
git merge-base --is-ancestor HEAD origin/dev || git merge-base --is-ancestor HEAD origin/main \
  || echo "Note: $(git rev-parse --short HEAD) isn't on dev yet; releases only take builds that reach main."

# Each app has its own version (scripts/app-version.sh). Hiku's Safari extension has its own copy of Hiku's.
for app in "${apps[@]}"; do
  [ -n "$(app_version "$app" <project.yml)" ] || fail "no $(app_version_key "$app") in project.yml."
done
hiku_version=$(app_version Hiku <project.yml)
manifest_version=$(sed -nE 's/^[[:space:]]*"version":[[:space:]]*"([0-9.]+)".*/\1/p' HikuExtension/Resources/manifest.json)
[ "$hiku_version" = "$manifest_version" ] \
  || fail "project.yml says Hiku is $hiku_version but HikuExtension/Resources/manifest.json says $manifest_version."
versions=$(for app in "${apps[@]}"; do printf '%s %s, ' "$app" "$(app_version "$app" <project.yml)"; done)

local_config=Config/Signing.local.xcconfig
[ -f "$local_config" ] || fail "$local_config is missing."
team=$(sed -nE 's/^[[:space:]]*DEVELOPMENT_TEAM[[:space:]]*=[[:space:]]*([A-Z0-9]+).*/\1/p' "$local_config" | tail -1)
[ -n "$team" ] || fail "no DEVELOPMENT_TEAM in $local_config."
grep -qE '^[[:space:]]*AMATSUBAME_APP_GROUP[[:space:]]*=[[:space:]]*YES' "$local_config" \
  || fail "set AMATSUBAME_APP_GROUP = YES in $local_config."

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
if [ $upload = 1 ]; then
  # The API key, from the keychain into a file only this run can read.
  . scripts/asc-key.sh
  load_asc_key "$work"
fi

build=$(date -u +%Y%m%d%H%M)
commit=$(git rev-parse HEAD)
out="build.noindex/testflight/$build"
mkdir -p "$out"
cat > "$work/ExportOptions.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>method</key><string>app-store-connect</string>
	<key>destination</key><string>export</string>
	<key>teamID</key><string>$team</string>
	<key>signingStyle</key><string>automatic</string>
	<key>manageAppVersionAndBuildNumber</key><false/>
	<key>uploadSymbols</key><true/>
</dict>
</plist>
EOF

# Each app's tag, pushed once its build is on App Store Connect.
tagged=()
tag_build() {
  tag_app_build "$1" "$build" "$commit"
  tagged+=("$(app_build_tag "$1" "$build")")
}

. scripts/mac-developer-id.sh

xcodegen >/dev/null
echo "Build $build (${versions%, }; commit $(git rev-parse --short HEAD)) of: ${apps[*]} ($([ $upload = 1 ] && echo uploading || echo "not uploading")$([ ${#platforms[@]} = 1 ] && echo ", iOS only"))"
mac_apps=()
for app in "${apps[@]}"; do
  for platform in "${platforms[@]}"; do
    archive="$out/$app-$platform.xcarchive"
    log="$out/$app-$platform.log"
    # The Mac builds are Apple silicon only (the OCR code's Float16 doesn't exist on Intel).
    extra=()
    [ "$platform" = macOS ] && extra=(ARCHS=arm64)
    echo "• $app ($platform): archiving"
    xcodebuild archive -project Amatsubame.xcodeproj -scheme "$app" -configuration Release \
      -destination "generic/platform=$platform" -archivePath "$archive" \
      -derivedDataPath "build.noindex/testflight/derived-$platform" \
      CURRENT_PROJECT_VERSION="$build" AMATSUBAME_APP_GROUP=YES AMATSUBAME_ICLOUD="${AMATSUBAME_ICLOUD:-YES}" ${extra[@]+"${extra[@]}"} -allowProvisioningUpdates >"$log" 2>&1 \
      || fail "archiving $app for $platform failed; see $log"
    if [ "$platform" = macOS ]; then
      # Homebrew, not TestFlight: Developer ID, notarized and stapled.
      echo "• $app (macOS): exporting with Developer ID$([ $upload = 1 ] && echo ", notarizing")"
      developer_id_app "$archive" "$out/$app-macOS" "$log" $([ $upload = 1 ] || echo --no-notarize)
      [ $upload = 1 ] || continue
      ditto -c -k --keepParent "$out/$app-macOS/$app.app" "$out/$app-$(app_version "$app" <project.yml)-$build.zip"
      mac_apps+=("$app")
      continue
    fi
    echo "• $app ($platform): exporting"
    xcodebuild -exportArchive -archivePath "$archive" -exportOptionsPlist "$work/ExportOptions.plist" \
      -exportPath "$out/$app-$platform" -allowProvisioningUpdates >>"$log" 2>&1 \
      || fail "exporting $app for $platform failed; see $log"
    [ $upload = 1 ] || continue
    package=$(find "$out/$app-$platform" -maxdepth 1 -name "*.ipa" | head -1)
    [ -n "$package" ] || fail "no .ipa for $app ($platform) in $out/$app-$platform"
    echo "• $app ($platform): uploading"
    xcrun altool --upload-package "$package" --api-key "$key_id" --api-issuer "$issuer" \
      --p8-file-path "$key_file" >>"$log" 2>&1 \
      || fail "uploading $app for $platform failed; see $log$([ ${#tagged[@]} -gt 0 ] && echo " (${tagged[*]} tagged: those uploads went through)")"
    tag_build "$app"
  done
done
if [ $upload = 1 ] && [ ${#mac_apps[@]} = 0 ]; then
  echo "Done: build $build is on its way to the Dev group (tags ${tagged[*]}), iOS only: the Homebrew casks weren't touched. Archives and logs are in $out."
elif [ $upload = 1 ]; then
  publish_mac
  echo "Done: build $build is on its way to the Dev group (tags ${tagged[*]}), and the Mac apps are on Homebrew as $(tr '[:upper:]' '[:lower:]' <<<"${mac_apps[*]/%/@dev}"). Archives and logs are in $out."
else
  echo "Done. Archives and logs are in $out."
fi
