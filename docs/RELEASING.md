# Releasing

Each app has its own version in `project.yml` (`YOMU_VERSION`, `MIRU_VERSION`, `KIKU_VERSION`,
`HIKU_VERSION`; an app's watch app, widgets and extension take its version), 0.x while in beta: the
middle number goes up for features, the last one for fix-only releases. Each app is released on its
own (`scripts/release.sh <App> <build number>`), tagged `<app>-<version>` (`miru-0.7.0`); releases up to
0.4.0 were all four together, tagged `v<version>`. The apps share one build number per Dev upload,
the upload time, which only goes up. Release with a `scripts/release.sh` that knows the per-app
versions: one from before them finds no version in the new `project.yml` and skips the version PR
without saying so. Don't release from a `main` checkout while `main` still has the old script.

- `scripts/upload-dev.sh` builds the current commit (normally `dev`) and tags it `<app>-build-<number>` for each app uploaded (`miru-build-202612231400`), plus `build-<number>`, which marks the build. `scripts/release.sh` reads the app's tag (a build
  from before those tags: `build-<number>`).
  The iPhone and iPad apps go to the TestFlight **Dev** group. The Mac apps don't go to TestFlight:
  they're exported with Developer ID, notarized and stapled, uploaded as `<App>-<version>-<build>.zip`
  to the rolling `dev` release of
  [zacaronii/homebrew-amatsubame](https://github.com/zacaronii/homebrew-amatsubame) (each Dev build
  replaces the last), and the `@dev` casks (`yomu@dev`, `miru@dev`, `kiku@dev`, `hiku@dev`) point at
  them. The script writes the `@dev` casks from the release casks, and each pair conflicts, since
  they're the same app (`scripts/homebrew-casks.sh`; `scripts/tests/homebrew-casks-test.sh` tests
  it offline). Both scripts check every cask with `ruby -c` and `brew style` before pushing the tap,
  since one broken cask stops every brew command that reads it. A release doesn't rebuild: it promotes a Dev build that has been in use, once
  `dev` has been merged into `main`.
- `scripts/upload-dev.sh --ios-only` sends only the iPhone and iPad apps to TestFlight and leaves the
  tap alone, so the `@dev` casks stay on the last full build (for a backup or test build).
- **Pinned backups.** `miru@mpv` is Miru's last mpv-only build (`docs/AETHER_PLAN.md`), kept while the
  player moves to AetherEngine. Its zip is on its own release in the tap (`mpv-final-<date>`, which no
  script touches), and its cask is written by hand, with a fixed version and sha and `livecheck skip`.
  `homebrew-casks.sh` adds `<app>@mpv` to the release and `@dev` casks' conflicts whenever the tap has
  one. It isn't in the app repo's releases, so it never becomes "latest" and doesn't publish Kaku.
- `scripts/release-status.sh [App …]` shows where each app stands: its last release, its version on
  `dev`, its newest Dev build (and whether that's on `main`), and how many pull requests since its
  release are its (counted as the notes are).
- `scripts/release.sh <App> <build number>` checks that build's commit (all four apps build and pass
  their tests, since they share the packages), tags it `<app>-<version>`, creates the GitHub
  pre-release "<App> <version>" with that app's notes, and opens the pull request that moves the
  app's version on `dev` to the next fix version (0.2.0 out → 0.2.1), so every Dev build already
  carries the version it would ship as. The notes list the pull requests since the app's last
  release that are the app's, grouped like `.github/release.yml`: those whose title names it
  (`Bug: Kiku, Yomu – …`; `All apps` is all four), and, for a title naming no app (a batch, say),
  those whose changes touch it by the pull-request checks' map (`scripts/ci-affected.py`: a change
  to a shared package counts for every app that uses it). So name every app a change is for in its
  title, and only those.
  The build is then added to the main tester group in App Store Connect.
- The same run makes the app's Mac app for Homebrew: the Dev build's notarized Mac app (or, if it's no
  longer on that Mac, the build's commit archived and signed the same way, `scripts/mac-developer-id.sh`),
  attached to the GitHub release as `<App>-<version>.zip`, and the app's release cask in the tap
  moved to it.
  `scripts/release.sh --mac-only <App> <build number>` redoes just that part for a released build.
- Kaku's Docker image (`ghcr.io/<owner>/amatsubame-kaku`, `.github/workflows/kaku-image.yml`) was
  published by the `v<version>` releases. App releases (`<app>-<version>`) don't publish it: Kaku's
  image changes only when Kaku does, through its own release:
  1. A Kaku PR moves `VERSION` in `Server/kaku/kaku/__init__.py`; once it's on `main`,
  2. `gh release create kaku-<version> --target <that commit> --prerelease --title "Kaku <version>" --notes "…"`
     (the version must be that `VERSION`, or the image job fails without pushing). The release
     pushes the image as `kaku-<version>` and `latest` (`.github/scripts/kaku-image-tags.sh`); a
     run by hand (Actions ▸ Kaku image) pushes the current commit as `edge`.
- The first feature (a PR labelled `idea` or `enhancement`) touching an app merged after its release
  also moves that app's version on `dev` to the next feature version (0.2.1 → 0.3.0). If that's forgotten, the release script stops and
  says so.

When:

- About every two weeks: ship what has merged into `dev` if it passes the checklist; skip the cycle if
  nothing worthwhile merged.
- A merged bug fix shouldn't wait more than about a week: do a fix-only release if needed.
- iCloud (Stats and settings across devices) works in the Developer ID copies too: their provisioning
  profile carries the App Group and the iCloud Documents container, and they use the same app data as
  the TestFlight Mac apps did.
- TestFlight builds expire after 90 days, so never go more than about two months between releases.
- Bigger features use a GitHub milestone (for example "v0.4.0") and ship once its issues are closed.

The checklist (the script checks the first, second, fourth and fifth, and asks about the third and sixth;
the last is a script of its own):

- All four apps build for iOS and macOS.
- The tests pass: the packages, the apps' unit tests and Kaku's. A Miru release also runs Miru's player UI tests that need local media (the pull-request checks run them only when the player changes): it stops at once unless `build.noindex/test-media` (from `scripts/make-test-media.sh`) or `CI_PLAYER_MEDIA=<folder>` has them.
- Every pull request since the last release was checked by hand.
- No open issue labelled "blocks release" is the app's: its title names the app, `All apps`, or no app (a blocker naming other apps stops only theirs).
- The version fits: the middle number for a release with features, the last for fixes only.
- The build has been in use in the Dev group for a day or two.
- Every app and extension has a privacy manifest: `scripts/check-privacy-manifests.sh
  build.noindex/testflight/<build number>/*.xcarchive` lists each bundle and fails on one without.
