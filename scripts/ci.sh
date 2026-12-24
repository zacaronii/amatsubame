#!/bin/bash
# The pull-request checks (.github/workflows/ci.yml), runnable the same way on a Mac:
#
#   scripts/ci.sh build [App …]           the apps (default: all four) for the iOS Simulator and for macOS
#   scripts/ci.sh packages [Package …]    `swift test` in those packages (default: every package that has tests)
#   scripts/ci.sh test <App>       the app's scheme tests (unit and UI) on an iOS simulator,
#                                  without the UI sweep and Hiku's extension lookups
#
# The builds aren't signed (CODE_SIGNING_ALLOWED=NO), the tests only ad hoc, and no secrets are
# read: the tests that need `.env`, a live server or real dictionaries skip themselves without
# their variables, and TEST_RUNNER_UITEST_OFFLINE=1 skips the demo servers too. Run `xcodegen` first.
#
# Output goes in build.noindex/ci (DerivedData; CI keeps its CompilationCache.noindex),
# build.noindex/ci-spm (the app's package checkouts, kept too) and build.noindex/ci-packages/<Package>
# (each package's own build).
# CI_SIMULATOR picks the simulator for `test` (default: iPhone 17 on the newest iOS).
# CI_PLAYER_MEDIA=<folder> (scripts/make-test-media.sh's output) runs Miru's player UI tests that need
# local media too; set it when scripts/ci-affected.py says player_media=true.
set -euo pipefail
cd "$(dirname "$0")/.."

derived=build.noindex/ci
spm=build.noindex/ci-spm
common=(-derivedDataPath "$derived" -clonedSourcePackagesDirPath "$spm" -skipPackagePluginValidation
        -skipMacroValidation CODE_SIGNING_ALLOWED=NO COMPILER_INDEX_STORE_ENABLE=NO ARCHS=arm64
        # Xcode's compilation cache is keyed by content, so it still hits after a fresh checkout's
        # new file times (the rest of DerivedData doesn't): it's what CI keeps between runs.
        COMPILATION_CACHE_ENABLE_CACHING=YES)

# Resolves the packages first, retrying: GitHub's release downloads (the binary targets) fail
# now and then on the runners.
resolve() {
  for try in 1 2 3; do
    xcodebuild -resolvePackageDependencies -quiet -scheme "$1" "${common[@]}" && return 0
    echo "::warning::resolving the packages failed (try $try of 3)"
    sleep $((try * 20))
  done
  return 1
}

step=${1:-}
case "$step" in
  build)
    shift
    apps=("$@")
    [ ${#apps[@]} -gt 0 ] || apps=(Yomu Miru Kiku Hiku)
    for app in "${apps[@]}"; do
      resolve "$app"
      echo "::group::$app (iOS Simulator)"
      xcodebuild build -quiet -scheme "$app" -destination 'generic/platform=iOS Simulator' "${common[@]}"
      echo "::endgroup::"
      echo "::group::$app (macOS)"
      # arm64 only: the OCR code's Float16 doesn't exist on Intel.
      xcodebuild build -quiet -scheme "$app" -destination 'platform=macOS,arch=arm64' "${common[@]}"
      echo "::endgroup::"
    done
    ;;
  packages)
    shift
    wanted=("$@")
    failed=()
    for dir in Packages/*/; do
      name=$(basename "$dir")
      [ -d "$dir/Tests" ] || continue
      if [ ${#wanted[@]} -gt 0 ] && [[ " ${wanted[*]} " != *" $name "* ]]; then continue; fi
      echo "::group::$name"
      # Like the app tests, a failed package runs once more (some tests wait on real time).
      if ! swift test --package-path "$dir" --scratch-path "build.noindex/ci-packages/$name"; then
        if swift test --package-path "$dir" --scratch-path "build.noindex/ci-packages/$name"; then
          echo "::warning::$name: swift test passed only on its second try"
        else
          failed+=("$name")
        fi
      fi
      echo "::endgroup::"
    done
    if [ ${#failed[@]} -gt 0 ]; then
      echo "::error::swift test failed in: ${failed[*]}"
      exit 1
    fi
    ;;
  test)
    app=${2:?usage: scripts/ci.sh test <Yomu|Miru|Kiku|Hiku>}
    simulator=${CI_SIMULATOR:-iPhone 17}
    results="build.noindex/ci-results/$app.xcresult"
    rm -rf "${results:?}"
    resolve "$app"
    # Left out: the UI sweep (screenshots and accessibility audits for the device matrix; it
    # reports, never fails, and takes minutes) and Hiku's extension lookups, which need the
    # extension turned on in the simulator's Settings first (docs/hiku.md).
    skip=(-skip-testing:"${app}UITests/SweepUITests")
    [ "$app" = Hiku ] && skip+=(-skip-testing:HikuUITests/ExtensionLookupUITests)
    # Signed ad hoc ("Sign to Run Locally": no certificate, no team) rather than not at all: the
    # simulator then grants the App Group, which the shared setup and Hiku's Settings need.
    # A failed test runs once more: CI's runners are slow enough that a UI test sometimes misses
    # a wait it makes on a Mac. One that fails twice fails the run; one that passed only on its
    # second try is named as a warning, so a test that keeps needing it gets looked at.
    log="build.noindex/ci-results/$app.log"
    mkdir -p build.noindex/ci-results
    status=0
    media=()
    if [ "$app" = Miru ] && [ -n "${CI_PLAYER_MEDIA:-}" ]; then
      [ -f "$CI_PLAYER_MEDIA/video.mp4" ] && [ -f "$CI_PLAYER_MEDIA/chapters.mp4" ] && [ -f "$CI_PLAYER_MEDIA/english.srt" ] \
        || { echo "CI_PLAYER_MEDIA=$CI_PLAYER_MEDIA has no video.mp4, chapters.mp4 and english.srt (scripts/make-test-media.sh)" >&2; exit 2; }
      media=(TEST_RUNNER_UITEST_PLAYER_VIDEO="$CI_PLAYER_MEDIA/video.mp4" TEST_RUNNER_UITEST_PLAYER_AUDIO_VIDEO="$CI_PLAYER_MEDIA/video.mp4"
             TEST_RUNNER_UITEST_PLAYER_CHAPTERS_VIDEO="$CI_PLAYER_MEDIA/chapters.mp4" TEST_RUNNER_UITEST_PLAYER_ENGLISH_FILE="$CI_PLAYER_MEDIA/english.srt")
      echo "Miru's player UI tests use the media in $CI_PLAYER_MEDIA"
    fi
    env ${media[@]+"${media[@]}"} TEST_RUNNER_UITEST_OFFLINE=1 xcodebuild test -scheme "$app" \
      -destination "platform=iOS Simulator,name=$simulator,OS=latest" \
      -retry-tests-on-failure -test-iterations 2 \
      -resultBundlePath "$results" "${skip[@]}" "${common[@]}" CODE_SIGNING_ALLOWED=YES CODE_SIGN_IDENTITY=- \
      2>&1 | tee "$log" || status=$?
    grep -oE "Test Case '-\[[^]]+\]' failed" "$log" | sed -E "s/Test Case '-\[([^]]+)\]' failed/\1/" | sort -u |
      while read -r test; do
        if grep -qF "Test Case '-[$test]' passed" "$log"; then
          echo "::warning::$app: $test passed only on its second try"
        fi
      done || true
    exit "$status"
    ;;
  *)
    sed -n '2,15p' "$0"
    exit 2
    ;;
esac
