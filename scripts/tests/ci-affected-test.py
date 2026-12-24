#!/usr/bin/env python3
"""Tests scripts/ci-affected.py offline, on a small made-up repository and on this one.

    python3 scripts/tests/ci-affected-test.py
"""
import importlib.util
import subprocess
import sys
import tempfile
import textwrap
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent.parent
spec = importlib.util.spec_from_file_location("ci_affected", ROOT / "scripts" / "ci-affected.py")
ci = importlib.util.module_from_spec(spec)
spec.loader.exec_module(ci)

PROJECT = """\
include:
  - path: extra.yml
name: Test
packages:
  Core:
    path: Packages/Core
targets:
  Yomu:
    type: application
    sources:
      - path: Yomu
    dependencies:
      - package: Reader
      - package: Core
  YomuUITests:
    sources:
      - path: YomuUITests
      - path: SharedUITests
  Miru:
    sources:
      - path: Miru
    dependencies:
      - package: Core
  Hiku:
    sources:
      - path: Hiku
    postBuildScripts:
      - script: "${SRCROOT}/scripts/build-step.sh"
  Tool:
    sources:
      - path: Tool
    dependencies:
      - package: Odd
"""
EXTRA = """\
targets:
  KikuWidgets:
    sources:
      - path: KikuWidgets
    info:
      path: KikuWidgets/Info.plist
    dependencies:
      - package: Core
"""


def package(deps=(), vendor=(), tests=True):
    lines = [f'.package(path: "../{d}")' for d in deps] + [f'.package(path: "../../Vendor/{v}")' for v in vendor]
    return "\n".join(lines), tests


class FakeRepo(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.TemporaryDirectory()
        root = Path(self.dir.name)
        (root / "project.yml").write_text(PROJECT)
        (root / "extra.yml").write_text(EXTRA)
        for name, (text, tests) in {"Core": package(), "Reader": package(["Core"], ["engine"]),
                                    "Odd": package(), "Lonely": package(["Core"], tests=False)}.items():
            folder = root / "Packages" / name
            folder.mkdir(parents=True)
            (folder / "Package.swift").write_text(textwrap.dedent(text))
            if tests:
                (folder / "Tests").mkdir()
        self.repo = ci.Repo(root)

    def tearDown(self):
        self.dir.cleanup()

    def run_on(self, *files):
        apps, packages, _ = ci.affected(self.repo, list(files))
        return sorted(apps), sorted(packages)

    def test_an_apps_own_folder_is_that_app_only(self):
        self.assertEqual(self.run_on("Miru/View.swift"), (["Miru"], []))
        self.assertEqual(self.run_on("KikuWidgets/Info.plist"), (["Kiku"], []))

    def test_a_shared_folder_builds_every_app_whose_targets_list_it(self):
        self.assertEqual(self.run_on("SharedUITests/Support.swift"), (["Yomu"], []))

    def test_a_package_builds_every_app_that_uses_it_and_tests_its_dependents(self):
        self.assertEqual(self.run_on("Packages/Core/Sources/A.swift"),
                         (["Kiku", "Miru", "Yomu"], ["Core", "Lonely", "Reader"]))
        self.assertEqual(self.run_on("Packages/Reader/Sources/A.swift"), (["Yomu"], ["Reader"]))

    def test_a_vendored_library_follows_the_package_naming_it(self):
        self.assertEqual(self.run_on("Vendor/engine/src/a.c"), (["Yomu"], ["Reader"]))

    def test_documentation_and_other_scripts_build_nothing(self):
        self.assertEqual(self.run_on("docs/a.md", "site/x.mdx", "scripts/upload-dev.sh", "README.md",
                                     ".github/release.yml", "Server/kaku/app.py"), ([], []))

    def test_the_release_and_upload_scripts_build_nothing(self):
        self.assertEqual(self.run_on("scripts/release.sh", "scripts/release-lib.sh", "scripts/release-status.sh",
                                     "scripts/build-tags.sh", "scripts/tests/release-lib-test.sh",
                                     "scripts/tests/build-tags-test.sh"), ([], []))

    def test_player_media_runs_only_for_the_player_or_when_everything_runs(self):
        for path in ["Miru/Playback/PlayerView.swift", "Miru/Lines/LinesView.swift", "MiruUITests/PlayerOptionsUITests.swift",
                     "Miru/PlayerRootView.swift", "Miru/PlayerEnvironment.swift", "Miru/PlayerMain.swift",
                     "Packages/Player/Sources/PlayerKit/A.swift", "Vendor/libfvad/src/fvad.c", "scripts/make-test-media.sh"]:
            self.assertTrue(ci.player_media(self.repo, [path]), path)
        for path in ["Miru/Settings/SettingsView.swift", "Miru/Watch/WatchView.swift", "Packages/Core/Sources/A.swift",
                     "Yomu/View.swift", "docs/miru.md", "scripts/upload-dev.sh"]:
            self.assertFalse(ci.player_media(self.repo, [path]), path)
        # The fail-safe (the checks themselves, an unknown script, a path not in the map) runs them too.
        for path in [".github/workflows/ci.yml", "scripts/new-helper.sh", "somewhere/new.txt"]:
            self.assertTrue(ci.player_media(self.repo, [path]), path)

    def test_a_script_not_known_to_be_outside_the_build_runs_everything(self):
        self.assertEqual(self.run_on("scripts/new-helper.sh"), (sorted(ci.APPS), ["Core", "Lonely", "Odd", "Reader"]))

    def test_build_wide_files_build_every_app(self):
        for path in ["project.yml", "extra.yml", "Config/Signing.xcconfig", "Shared/App.entitlements",
                     "scripts/build-step.sh"]:
            self.assertEqual(self.run_on(path)[0], sorted(ci.APPS), path)

    def test_fails_safe_on_anything_it_cannot_place(self):
        everything = (sorted(ci.APPS), ["Core", "Lonely", "Odd", "Reader"])
        self.assertEqual(self.run_on("NewFolder/file.swift"), everything)
        self.assertEqual(self.run_on("Packages/Unknown/Sources/a.swift"), everything)
        self.assertEqual(self.run_on("Vendor/unused/a.c"), everything)
        # A target that isn't one of the four apps (Tool) uses Odd: it can't be placed either.
        self.assertEqual(self.run_on("Packages/Odd/Sources/a.swift"), everything)
        self.assertEqual(self.run_on("Tool/main.swift"), everything)

    def test_the_checks_themselves_run_everything(self):
        for path in [".github/workflows/ci.yml", "scripts/ci.sh", "scripts/ci-affected.py"]:
            self.assertEqual(self.run_on(path)[0], sorted(ci.APPS), path)

    def test_the_output_lists_only_packages_with_tests(self):
        out = subprocess.run([sys.executable, "-I", str(ROOT / "scripts" / "ci-affected.py"), "--root", self.dir.name,
                              "--files", "-"], input="Packages/Core/Sources/A.swift\n", capture_output=True,
                             text=True, check=True).stdout
        self.assertIn('apps=["Yomu", "Miru", "Kiku"]', out)
        self.assertIn('packages=["Core", "Reader"]', out)


class ThisRepo(unittest.TestCase):
    """The real map, on paths whose answer won't change without a deliberate move."""

    def setUp(self):
        self.repo = ci.Repo(ROOT)

    def apps(self, path):
        return sorted(ci.affected(self.repo, [path])[0])

    def test_single_app_packages(self):
        self.assertEqual(self.apps("Packages/Readers/Sources/Readers/x.swift"), ["Yomu"])
        self.assertEqual(self.apps("Packages/Player/Sources/PlayerKit/x.swift"), ["Miru"])
        self.assertEqual(self.apps("Packages/Browser/Sources/BrowserKit/x.swift"), ["Hiku"])
        self.assertEqual(self.apps("Packages/KikuWatchLink/Sources/KikuWatchLink/x.swift"), ["Kiku"])

    def test_shared_packages_reach_all_four(self):
        for package in ["Core", "Dictionary", "Lookup", "Anki", "AppCommon", "AudiobookshelfKit"]:
            self.assertEqual(self.apps(f"Packages/{package}/Sources/x.swift"), sorted(ci.APPS), package)
        self.assertEqual(self.apps("Vendor/hoshidicts/src/query.cpp"), sorted(ci.APPS))

    def test_app_folders(self):
        self.assertEqual(self.apps("KikuWatch/ContentView.swift"), ["Kiku"])
        self.assertEqual(self.apps("HikuExtension/Resources/manifest.json"), ["Hiku"])
        self.assertEqual(self.apps("SharedUITests/NewUserTourSupport.swift"), sorted(ci.APPS))


if __name__ == "__main__":
    unittest.main()
