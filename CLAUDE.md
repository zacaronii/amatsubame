# Amatsubame: Japanese immersion apps

Instructions for AI coding agents working on this repo. Focused apps in one repo, under the brand Amatsubame (names and icons: docs/NAMING.md). The original plan is docs/PLAN.md; the audio app and transcriber are planned in docs/AUDIO_PLAN.md, and Kiku's automatic downloads and watch playback in docs/KIKU_PLAN.md. Read the doc for the area you're working on before starting, and plan larger changes before writing code.

## Project map
The Xcode project is generated as `Amatsubame.xcodeproj` from `project.yml`.

| App | What it does | Target / scheme | Built app | Bundle ID | Notes |
| --- | --- | --- | --- | --- | --- |
| **Yomu** (読む) | Kavita manga + EPUB, OCR, read-along | `Yomu` (tests `YomuTests`, `YomuUITests`) | `Yomu.app` | `com.amatsubame.yomu` | [docs/yomu.md](docs/yomu.md) |
| **Miru** (見る) | Jellyfin + mpv, tappable subtitles | `Miru` (`MiruTests`, `MiruUITests`) | `Miru.app` | `com.amatsubame.miru` | [docs/miru.md](docs/miru.md) |
| **Hiku** (引く) | Safari Web Extension + its container app | `Hiku` (+ `HikuExtension`; `HikuUITests`) | `Hiku.app` | `com.amatsubame.hiku` (extension `.hiku.extension`) | [docs/hiku.md](docs/hiku.md) |
| **Kiku** (聞く) | Audiobookshelf podcasts and audiobooks, transcripts from Kaku; CarPlay; Apple Watch remote (`KikuWatch` + `KikuWatchWidgets`, embedded) | `Kiku` (`KikuTests`, `KikuUITests`; watch: `KikuWatch` scheme) | `Kiku.app` | `com.amatsubame.kiku` (watch `.kiku.watchkitapp`) | [docs/kiku.md](docs/kiku.md), [docs/watch.md](docs/watch.md) |
| **Kaku** (書く) | Transcriber container on a GPU machine: Audiobookshelf podcasts and books → timed Japanese transcripts; Jellyfin episodes on request (Miru subtitles) | `Server/kaku` | | | [docs/kaku.md](docs/kaku.md) |

The Swift modules are named after the targets (`Yomu`, `Miru`, `Kiku`, `Hiku`, `HikuExtension`). The shared setup uses the App Group `group.com.amatsubame` and the shared Keychain service `com.amatsubame.shared`. Yomu's link scheme is `amatsubame-yomu`. `SharedUITests/` holds UI test support the apps' UI test targets share.

Shared code is in `Packages/*`. Keep app-specific code out of shared packages, and keep shared UI (settings, queue) in a shared package rather than an app target.
- `Core`: database (GRDB), outbox, accounts, Keychain, the shared setup (`SharedSetup`, `SetupSharing`).
- `AppCommon`: `CommonEnvironment` (database, outbox and worker, dictionaries, lookup, mining, Anki, accounts) and the shared screens (dictionaries, audio sources, AnkiConnect, cards, queue, Search, About, `ServerRow`, `ServerSettingsModel`), the transcript pieces Miru and Kiku share (`TappableLine` with word marks, `LineLookup`, `CardSource.miscInfo`), and the audio pieces Kiku and Yomu's read-along share (`AudioPlayer`, `ClipPlayer`, `AudioClips`, the Audiobookshelf and Kaku settings, `AudioServers`). It uses the default-MainActor setting like the app targets.
- `Dictionary` (hoshidicts import and lookup, text scanning), `Lookup` (the one `LookupService` and popup, word audio, `TextTapBridge.js`), `Anki` (AnkiConnect and mining).
- `KavitaKit`, `JellyfinKit`, `JimakuKit`, `AudiobookshelfKit` (with the Kaku client Kiku, Yomu and Miru use), `KechimochiKit`, `HachidoriKit` (a linked client of a Hachidori host: docs/hachidori.md): API clients with fixture tests.
- `KikuWatchLink`: the messages Kiku and its watch app exchange (docs/watch.md).
- `Readers` (manga and EPUB readers), `OCR` (manga OCR), `Player` (module `PlayerKit`: mpv, `MediaClipper`, subtitles, sync), `Browser` (module `BrowserKit`: the extension's native side).
- Each app wraps `common` in its own environment (`AppEnvironment` in Yomu, `PlayerEnvironment` in Miru, `KikuEnvironment`), passes its outbox handlers through `appHandlers`, injects both into SwiftUI, and writes its own Settings screen from the shared rows.
- Data: each app has its own container; the shared setup (App Group) holds dictionaries, audio sources and AnkiConnect. See [docs/shared.md](docs/shared.md), with downloads, mining tests and AnkiConnect notes.

Contributor-specific details (your devices, simulators, local folders, server specifics) can go in an optional gitignored `CLAUDE.local.md` next to this file, which loads alongside it.

## Issues
- Bugs and ideas are tracked as GitHub issues (`gh issue list`). Work from them only when asked. Plan the fix first, and put `Fixes #N` in the commit that fixes one. It closes when the fix reaches `main`; meanwhile give the issue the `in dev` label once its PR merges into `dev`.
- **Branches** (README ▸ Branches): branch from `dev` and open the PR into `dev`; merge it yourself once the four apps build (macOS included) and the tests pass, then upload a Dev build (`scripts/upload-dev.sh` from `dev`) so the owner can try it. Don't stack PRs on each other's branches. `main` moves only through the `dev` → `main` PR, which the owner approves. A problem found after a merge gets a new PR into `dev` (labelled `follow-up` if what it fixes isn't released yet), not a reopened one.
- **Titles:** `<Prefix>: <App> – <what>`, e.g. `Bug: Yomu – EPUB page jumps back after a lookup`. Older titles use Reader/Player/Extension. Name every app a change is for, and only those: an app's release notes and blockers go by the apps titles name (`All apps` is all four).

  | Prefix | Means | Label |
  | --- | --- | --- |
  | `FR:` | feature request | `idea` |
  | `Bug:` | broken or wrong | `bug` |
  | `Polish:` | works but feels off | `polish` |
  | `Perf:` | slow or heavy | `perf` |
  | `Q:` | question, look into it | `question` |

- **Pull requests** get the issue's type label (`bug`, `idea`, `polish`, `perf`, `documentation`), or `chore`/`test` for changes users don't see: release notes are grouped by them (`.github/release.yml`). An issue labelled `blocks release` stops the release of the apps its title names (every app's when it names none, or `All apps`).
- **Labels:** issues filed from a phone often have none. When going through issues, add the label from the prefix, plus the app's label from the name in the title: `Reader` (Yomu), `Player` (Miru), `Extension` (Hiku), `Kiku`, `Kaku`, or `Shared` for the shared screens and packages that every app uses (title `<Prefix>: All apps – …`). If a title has no prefix, pick the closest one and ask if unsure.

## Stack
- Swift 6, SwiftUI, Observation. Multiplatform targets: iOS, iPadOS, macOS 26.
- XcodeGen: edit project.yml, never the .xcodeproj. Run `xcodegen` after changing it.
- Signing: `Config/Signing.xcconfig` (committed: empty `DEVELOPMENT_TEAM`, `BUNDLE_ID_PREFIX = com.amatsubame`) includes an optional gitignored `Config/Signing.local.xcconfig` that sets your team and, for anyone else's devices, their own prefix. Every target's bundle ID is `$(BUNDLE_ID_PREFIX).<app>`; Hiku finds its extension as its own bundle ID + `.extension`. `AMATSUBAME_APP_GROUP = YES` there turns on the App Group outside the simulator (paid team; docs/shared.md). `AMATSUBAME_ICLOUD = YES` (set by the upload and release scripts) adds iCloud for Stats across devices. Simulator builds need no team.
- GRDB for all persistence, with one approved exception: dictionary *content* is stored in hoshidicts' own format (Application Support/Dictionaries/<id>). Dictionary metadata, order, settings, audio sources and lookup history stay in GRDB. MPVKit (LGPL build) for video. Core ML for OCR.
- Speech detection for subtitle sync: libfvad (BSD-3-Clause, WebRTC's VAD), vendored in `Vendor/libfvad` (see its VENDORED.md).
- Dictionary engine: hoshidicts (GPL-3.0) as bee-san's fork, the one Hachidori ships, vendored in `Vendor/hoshidicts` at the commit the latest Hachidori release pins and called only through its C API (`CHoshiDicts`, no C++ interop in Swift). Update it with `scripts/update-hoshidicts.sh` (a weekly workflow opens an issue when a release moves the pin); see `Vendor/hoshidicts/VENDORED.md`.
- Manga OCR: nemu-ocr-coreml (Apache-2.0) Core ML models, pinned by Hugging Face commit and SHA-256 in `OCRModelStore` and `scripts/fetch-ocr-models.sh` (keep both in sync). The app downloads them in Settings → Manga OCR; nothing is bundled or committed.
- Licenses: the apps are GPL-3.0 (`LICENSE`), Kaku is MIT (`Server/kaku/LICENSE`); third-party notices in `THIRD_PARTY_NOTICES.md` (update it when adding a dependency).
- Icons: the swift's SVGs in `Design/icons/<App>/` are the source (`python3 Design/make_icons.py` renders their PNGs). Each app has a layered `Resources/AppIcon.icon` (built by `python3 Design/make_layered_icon.py Design/icons/<App> <target>/Resources/AppIcon.icon`, with dark images for Dark and a light `-foreground-mono` swift for Tinted and Clear) and an `AppIcon.appiconset` fallback: the flattened `-icon-1024.png`, and Mac sizes rendered from the `.icon` with Icon Composer's `ictool` (`/Applications/Xcode.app/Contents/Applications/Icon Composer.app/Contents/Executables/ictool`; `/usr/bin/ictool` is actool). Hiku's extension icons (`HikuExtension/Resources/icon-*.png`) are its iOS Default rendition. Setup's Welcome shows each app's `WelcomeIcon` image: `icon-1024.png` scaled to 288 px (`sips -Z 288`); refresh it when the icon changes.

## Rules
- All network writes (progress, Anki cards) go through the Outbox. Never call the server directly from UI.
  - One exception: the Lines live feed's Pause/Resume of another Jellyfin device is a live control command, sent directly from its model (a pause delivered late would be wrong).
- One shared LookupService and LookupPopup (in `Packages/Lookup`) used by every app: Yomu, Miru, Kiku and Hiku's rendering.
- Secrets only in Keychain. No hardcoded server URLs or keys. Live-test values come from a gitignored `.env`, handed to tests through environment variables; never commit them, and scrub recorded fixtures.
- Keep every target building, macOS included, after every change.
- Write unit tests for parsing, deinflection, the outbox and API clients (with recorded JSON fixtures).
- Verify Kavita, Jellyfin and Audiobookshelf endpoint shapes against the server versions you test with; don't assume.
- Live checks against real servers: record whatever progress a test changes and restore it afterwards, and send test cards only to a scratch deck.
- Shared stored data only grows: what more than one app or version reads (the shared setup, shared Keychain items, iCloud Stats and sync files) gets new fields, never renamed or removed ones (docs/shared.md).

## Defaults the apps are built around
- Anki note type: Lapis is the built-in preset (field names are read via AnkiConnect `modelFieldNames`, never hardcoded).
- Dictionaries: Yomitan-format zips; the apps recommend Hachidori's defaults (Jitendex, JMnedict, Bee's Ultimate Kanji Dictionary, Jiten frequency, Bee's Ultimate Grammar Dictionary), with Kanjium (pitch accent) as an optional extra.
- AnkiConnect reachable from the devices (with an API key), ideally syncing to AnkiWeb.

## Commands
- Generate project: `xcodegen` (writes `Amatsubame.xcodeproj`).
- Build output goes in `build.noindex/` (Spotlight skips it, so it doesn't list stray copies of the apps). Pass `-derivedDataPath build.noindex/<name>`; Mac Release builds need `ARCHS=arm64` (the OCR code's Float16 doesn't exist on Intel).
- Test: `xcodebuild test -scheme Yomu -destination 'platform=iOS Simulator,name=<any current iPhone>'`, `-scheme Miru` (its UI test runs in memory via `UITEST_PLAYER=1`), `-scheme Kiku` (`UITEST_KIKU=1`) and `-scheme Hiku`.
- Package tests: `swift test` inside a package folder (e.g. `Packages/Dictionary`).
- Docs site (amatsubame.com): Astro Starlight in `site/` (`npm install`, then `npm run dev` or `npm run build`). Pages are in `site/src/content/docs/`; a push to main that touches `site/` publishes it through `.github/workflows/site.yml` (GitHub Pages). Update the user guides when a feature they describe changes.
- Mac build: `xcodebuild build -scheme Yomu -destination 'platform=macOS'` (and `-scheme Miru`, `-scheme Kiku`, `-scheme Hiku`).
- Area-specific test setups (live Kavita, real dictionaries, OCR models, Jimaku, sync, the extension) are in each app's doc above.
- TestFlight and releases (README ▸ Releasing): `scripts/upload-dev.sh [--no-upload] [App …]` archives each app for iOS and macOS with the upload time as build number, uploads it to the Dev group and tags the commit `<app>-build-<number>` for each app uploaded, plus `build-<number>` (needs the paid team, `AMATSUBAME_APP_GROUP = YES` and an App Store Connect API key in the keychain; see the script's header). `scripts/release.sh <App> <build number>` releases one app: it checks that build's commit (all four apps build and pass their tests), tags `<app>-<version>` (`miru-0.7.0`), creates the GitHub pre-release with that app's notes and opens the PR that moves the app to its next fix version (0.2.0 → 0.2.1; the first merged feature for the app moves it to 0.3.0 instead, and the script stops a feature release with a fix number). It also exports the app's Mac app with Developer ID, notarizes it, attaches it to the release and updates its Homebrew cask (`<owner>/homebrew-amatsubame`); `--check-only` runs just the checks, `--mac-only` just the Homebrew part for a released build. `scripts/release-status.sh` shows where each app stands. Kaku has its own `kaku-<version>` release (docs/RELEASING.md). The API key helper is `scripts/asc-key.sh`. Each app has a `PrivacyInfo.xcprivacy`; update it when code starts using another required-reason API.
- Kaku: `python3 -m pytest -q tests` in `Server/kaku` (no GPU needed). To run it: `docker compose up -d --build` in `Server/kaku` with a filled-in `.env` from `env.example` (details in docs/kaku.md).
