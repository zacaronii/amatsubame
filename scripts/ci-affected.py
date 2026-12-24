#!/usr/bin/env python3
"""Which apps to build and test, and which packages to `swift test`, for a set of changed files.

    scripts/ci-affected.py --base <ref> [--head <ref>]   the files changed between them (git diff base...head)
    scripts/ci-affected.py --files <file>                 one path per line ("-" for stdin)

Prints `apps=<JSON list>`, `packages=<JSON list>` and `player_media=true|false` (for $GITHUB_OUTPUT),
and on stderr why each file counts. `player_media` says whether Miru's player UI tests that need local
media (scripts/make-test-media.sh) should run: when Miru's playback code (with the player files at
Miru's root), its UI tests, the Player package or its vendored speech detection changed, or whenever
the fail-safe runs everything. The pull-request checks (.github/workflows/ci.yml) use it, and release
notes per app use the same map (scripts/release.sh).

The map is read from the repository each time, so nobody keeps it by hand:
- each target's own folders (its `sources` and other `path:` entries in project.yml and the files it
  includes) belong to the app the target is named after (Yomu…, Miru…, Kiku…, Hiku…);
- a package belongs to every app that uses it directly or through other packages (the
  `package:` entries in project.yml, then the `path: "../X"` dependencies in each Package.swift),
  and a folder in Vendor/ to every package that names it;
- a changed package is tested with every package that depends on it.

It fails safe: a path it can't place builds and tests every app and every package, a script not
known to be outside the build included. Only the paths listed in SKIP and NOT_BUILD_SCRIPTS
(documentation, the website, Kaku, the design sources, release and upload scripts) leave the apps alone.
--all lists every app and package (pushes to dev, a run by hand, a PR labelled full-ci).
"""
from __future__ import annotations

import argparse
import json
import re
import subprocess
import sys
from pathlib import Path

APPS = ["Yomu", "Miru", "Kiku", "Hiku"]

# Build-wide settings and the checks themselves: every app.
ALL_APPS = ["project.yml", "Config/", "Shared/"]
# The checks' own definition: everything, packages too.
EVERYTHING = [".github/workflows/ci.yml", "scripts/ci.sh", "scripts/ci-affected.py", "scripts/tests/ci-affected-test.py"]
# Nothing the apps are built from.
SKIP = ["docs/", "site/", "Server/", "Design/", ".github/", "README.md", "CLAUDE.md", "CREDITS.md",
        "THIRD_PARTY_NOTICES.md", "LICENSE", ".gitignore"]
# What Miru's media-dependent player UI tests cover (player_media).
# The player screen's own files at Miru's root count too: the tests open the player through them.
# (Core, which PlayerKit uses, doesn't: it would run them on most changes. Miru's release check
# always runs them instead: scripts/release.sh.)
PLAYER_MEDIA = ["Miru/Playback/", "Miru/Lines/", "Miru/PlayerEnvironment.swift", "Miru/PlayerMain.swift",
                "Miru/PlayerRootView.swift", "MiruUITests/", "Packages/Player/", "Vendor/libfvad/",
                "scripts/make-test-media.sh"]
# Scripts known not to take part in building or testing the apps: releases, uploads, tooling run by
# hand. Any other script counts as part of the build (a helper ci.sh or a build phase might call).
# (Scripts that tests name, such as make-test-media.sh, fetch-ocr-models.sh and the parity ones, aren't here.)
NOT_BUILD_SCRIPTS = ["scripts/release.sh", "scripts/upload-dev.sh", "scripts/app-version.sh", "scripts/asc-key.sh",
                     "scripts/homebrew-casks.sh", "scripts/mac-developer-id.sh", "scripts/update-hoshidicts.sh",
                     "scripts/check-privacy-manifests.sh", "scripts/readme-gif.py", "scripts/readme-screenshots.sh",
                     "scripts/analyze-page-turns.swift", "scripts/tests/homebrew-casks-test.sh",
                     "scripts/build-tags.sh", "scripts/tests/build-tags-test.sh", "scripts/release-lib.sh",
                     "scripts/tests/release-lib-test.sh", "scripts/release-status.sh"]


class Repo:
    def __init__(self, root: Path):
        self.root = root
        self.projects = [root / "project.yml"] + [root / p for p in self._includes(root / "project.yml")]
        self.targets = self._targets()          # target name -> {"paths": [...], "packages": [...]}
        self.packages = self._packages()        # package name -> {"deps": set, "vendor": set, "tests": bool}
        self.build_scripts = self._build_scripts()

    @staticmethod
    def _includes(project: Path) -> list[str]:
        text = project.read_text()
        block = re.search(r"^include:\n((?:[ \t]+.*\n)+)", text, re.M)
        return re.findall(r"path:\s*(\S+)", block.group(1)) if block else []

    def _targets(self) -> dict[str, dict]:
        targets: dict[str, dict] = {}
        for project in self.projects:
            section = None
            current = None
            for line in project.read_text().splitlines():
                top = re.match(r"^(\w+):", line)
                if top:
                    section, current = top.group(1), None
                    continue
                if section != "targets":
                    continue
                name = re.match(r"^  (\w+):\s*$", line)
                if name:
                    current = targets.setdefault(name.group(1), {"paths": [], "packages": []})
                    continue
                if current is None:
                    continue
                package = re.match(r"^\s+- package:\s*(\w+)", line)
                if package:
                    current["packages"].append(package.group(1))
                    continue
                path = re.match(r"^\s+(?:- )?path:\s*\"?([^\s\"]+)\"?", line)
                if path:
                    current["paths"].append(path.group(1).rstrip("/"))
        return targets

    def _packages(self) -> dict[str, dict]:
        packages: dict[str, dict] = {}
        for manifest in sorted((self.root / "Packages").glob("*/Package.swift")):
            folder = manifest.parent
            text = manifest.read_text()
            deps = set(re.findall(r'path:\s*"\.\./([A-Za-z0-9_-]+)"', text))
            vendor = set(re.findall(r'path:\s*"\.\./\.\./Vendor/([A-Za-z0-9_-]+)"', text))
            packages[folder.name] = {"deps": deps, "vendor": vendor, "tests": (folder / "Tests").is_dir()}
        return packages

    def _build_scripts(self) -> set[str]:
        """Scripts the build runs (named in a project file), which count as build-wide."""
        found = set()
        for project in self.projects:
            found.update(re.findall(r"(scripts/[A-Za-z0-9_./-]+)", project.read_text()))
        return found

    @staticmethod
    def app_of(target: str) -> str | None:
        return next((app for app in APPS if target.startswith(app)), None)

    def closure(self, package: str) -> set[str]:
        """The package and everything it depends on."""
        seen, todo = set(), [package]
        while todo:
            name = todo.pop()
            if name in seen:
                continue
            seen.add(name)
            todo.extend(self.packages.get(name, {}).get("deps", ()))
        return seen

    def apps_using(self, package: str) -> set[str] | None:
        """None when a target that isn't one of the four apps' uses it (can't place it)."""
        apps: set[str] = set()
        for target, info in self.targets.items():
            if any(package in self.closure(direct) for direct in info["packages"]):
                app = self.app_of(target)
                if app is None:
                    return None
                apps.add(app)
        return apps

    def dependents(self, package: str) -> set[str]:
        """The package and every package that depends on it."""
        return {name for name in self.packages if package in self.closure(name)}


def under(path: str, prefixes: list[str]) -> bool:
    return any(path == p.rstrip("/") or path.startswith(p if p.endswith("/") else p + "/") for p in prefixes)


def affected(repo: Repo, files: list[str]) -> tuple[set[str], set[str], list[str]]:
    apps, packages, reasons, _ = affected_all(repo, files)
    return apps, packages, reasons


def player_media(repo: Repo, files: list[str]) -> bool:
    """Whether the media-dependent player UI tests should run: a player path changed, or the
    fail-safe ran everything."""
    return any(under(path.strip(), PLAYER_MEDIA) for path in files if path.strip()) or affected_all(repo, files)[3]


def affected_all(repo: Repo, files: list[str]) -> tuple[set[str], set[str], list[str], bool]:
    """affected(), plus whether the fail-safe ran everything."""
    apps: set[str] = set()
    packages: set[str] = set()
    reasons: list[str] = []
    all_packages = {name for name, info in repo.packages.items()}
    fail_safe = False

    def everything(path: str, why: str):
        nonlocal fail_safe
        fail_safe = True
        apps.update(APPS)
        packages.update(all_packages)
        reasons.append(f"{path}: {why} → every app and package")

    for path in files:
        path = path.strip()
        if not path:
            continue
        if under(path, EVERYTHING):
            everything(path, "the checks themselves")
            continue
        if path in repo.build_scripts:
            apps.update(APPS)
            reasons.append(f"{path}: a script the build runs → every app")
            continue
        if under(path, ALL_APPS) or path in [p.name for p in repo.projects]:
            apps.update(APPS)
            reasons.append(f"{path}: build-wide → every app")
            continue
        parts = path.split("/")
        if parts[0] == "Packages" and len(parts) > 2:
            name = parts[1]
            users = repo.apps_using(name) if name in repo.packages else None
            if users is None:
                everything(path, f"package {name} can't be placed")
                continue
            apps.update(users)
            packages.update(repo.dependents(name))
            reasons.append(f"{path}: package {name} → {', '.join(a for a in APPS if a in users) or 'no app'}")
            continue
        if parts[0] == "Vendor" and len(parts) > 2:
            name = parts[1]
            users = {p for p, info in repo.packages.items() if name in info["vendor"]}
            placed = [repo.apps_using(p) for p in users]
            if not users or any(u is None for u in placed):
                everything(path, f"Vendor/{name} can't be placed")
                continue
            for p, u in zip(users, placed):
                apps.update(u)
                packages.update(repo.dependents(p))
            reasons.append(f"{path}: Vendor/{name} (used by {', '.join(sorted(users))})")
            continue
        owners = {repo.app_of(t) for t, info in repo.targets.items() if under(path, info["paths"])}
        if owners:
            if None in owners:
                everything(path, "a target that isn't one of the apps")
                continue
            apps.update(owners)
            reasons.append(f"{path}: {', '.join(a for a in APPS if a in owners)}")
            continue
        if under(path, SKIP) or path in NOT_BUILD_SCRIPTS:
            reasons.append(f"{path}: not part of the apps → skipped")
            continue
        if path.startswith("scripts/"):
            everything(path, "a script not known to be outside the build")
            continue
        everything(path, "not in the map")
    return apps, packages, reasons, fail_safe


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("--base")
    parser.add_argument("--head", default="HEAD")
    parser.add_argument("--files")
    parser.add_argument("--all", action="store_true")
    parser.add_argument("--root", default=str(Path(__file__).resolve().parent.parent))
    args = parser.parse_args()
    root = Path(args.root)
    if args.all:
        files = ["(everything)"]
    elif args.files:
        text = sys.stdin.read() if args.files == "-" else Path(args.files).read_text()
        files = text.splitlines()
    elif args.base:
        files = subprocess.run(["git", "-C", str(root), "diff", "--name-only", "--no-renames", f"{args.base}...{args.head}"],
                               check=True, capture_output=True, text=True).stdout.splitlines()
    else:
        parser.error("give --base or --files")
    apps, packages, reasons = affected(Repo(root), files)
    for reason in reasons:
        print(reason, file=sys.stderr)
    tested = sorted(p for p in packages if Repo(root).packages[p]["tests"])
    print("apps=" + json.dumps([a for a in APPS if a in apps]))
    print("packages=" + json.dumps(tested))
    print("player_media=" + ("true" if files == ["(everything)"] or player_media(Repo(root), files) else "false"))
    return 0


if __name__ == "__main__":
    sys.exit(main())
