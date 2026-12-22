# Contributing

Bugs and ideas are GitHub issues (the issue forms ask for the app, version and device). Work goes issue →
branch → pull request → `dev`, and `dev` goes to `main` when it has been tried and is ready to ship.
[CLAUDE.md](../CLAUDE.md) has the conventions: titles, labels, tests.

## Branches

- **`dev`** is where work lands. Each fix or feature is a branch from `dev` and a pull request back
  into it, merged once the builds and tests pass. Dev builds (TestFlight for iPhone and iPad, the
  `@dev` Homebrew casks for Mac) come from `dev`, so testing always covers everything merged so far.
- **`main`** only gets what has been tried. One pull request, `dev` → `main` (labelled `chore`), is
  merged when the next release is ready; releases come from `main`. It stays the default branch, so
  `Fixes #N` closes an issue when its fix reaches `main`. Until then the issue carries `in dev`.
- **Something wrong after a merge** gets a new pull request into `dev`, not a reopened one. If the
  problem was in something not yet released, label it `follow-up`: release notes leave it out, since
  users only ever see the fixed version. A change that breaks `dev` badly can be reverted (GitHub's
  Revert button on the pull request) and redone.
- **An urgent fix for a release** is a branch from `main` and a pull request into it; `main` is then
  merged into `dev`.

## Checks

Every pull request into `dev`, and every push to it, runs `.github/workflows/ci.yml` on GitHub's
macOS runners (Xcode 27.2):
- the apps build for the iOS Simulator and for macOS;
- the packages' `swift test`;
- each app's unit and UI tests on an iPhone simulator.

A pull request runs only what its changes touch: `scripts/ci-affected.py` maps the changed files to
the apps and packages built from them (`--files` takes a list to try it). A change to a shared
package or the project runs every app that uses it, and anything it can't place, a new script
included, runs everything. Documentation, the website, Kaku and the release scripts run nothing.
Pushes to `dev`, a run started by hand and a pull request labelled `full-ci` run all of it. The
`CI result` check sums up the run (a job that wasn't needed counts as passed, a cancelled one as
failed).

The steps are `scripts/ci.sh` (`build [App …]`, `packages [Package …]`, `test <App>`), so
`xcodegen && scripts/ci.sh test Miru` runs the same check on a Mac. CI uses no secrets and no certificate.

Tests that need `.env`, a live server or real dictionaries skip themselves without their variables,
and `TEST_RUNNER_UITEST_OFFLINE=1` skips the demo servers. Run those on a Mac as the app docs
describe, along with the UI sweep and Hiku's extension lookups, which CI leaves out.

The runners are slower than a Mac, so a failed test (or package) runs once more: failing twice
fails the run, and passing only on the second try shows as a warning naming the test, so one
that keeps needing it gets fixed. A failed run keeps the app's `.xcresult` (screenshots and
recordings) as an artifact for a week.
