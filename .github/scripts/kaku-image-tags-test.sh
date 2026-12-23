#!/bin/bash
# Tests .github/scripts/kaku-image-tags.sh offline with a made-up kaku/__init__.py.
#
#   .github/scripts/kaku-image-tags-test.sh
set -euo pipefail
cd "$(dirname "$0")/../.."
fail() { echo "error: $*" >&2; exit 1; }
work=$(mktemp -d "${TMPDIR:-/tmp}/kaku-image-tags-test.XXXXXX")
trap 'rm -rf "${work:?}"' EXIT
init="$work/__init__.py"
printf "\"\"\"Kaku.\"\"\"\n\nVERSION = '1.14.0'\n" >"$init"
tags() { .github/scripts/kaku-image-tags.sh "$@" "$init"; }
image=ghcr.io/someone/amatsubame-kaku

[ "$(tags release kaku-1.14.0 SomeOne)" = "tags=$image:kaku-1.14.0,$image:latest
kaku=1.14.0" ] || fail "Kaku's release: $(tags release kaku-1.14.0 SomeOne)"
if out=$(tags release kaku-1.13.0 someone 2>&1); then fail "a Kaku release that isn't VERSION pushed: $out"; fi
grep -q "says Kaku is 1.14.0" <<<"$out" || fail "mismatch error: $out"
[ "$(tags release v0.4.0 someone | head -1)" = "tags=$image:0.4.0,$image:kaku-1.14.0,$image:latest" ] \
  || fail "a v<version> release: $(tags release v0.4.0 someone)"
if out=$(tags release miru-0.7.0 someone 2>&1); then fail "an app release pushed Kaku: $out"; fi
[ "$(tags workflow_dispatch dev someone | head -1)" = "tags=$image:edge" ] || fail "run by hand: $(tags workflow_dispatch dev someone)"
[ "$(tags pull_request 12/merge someone | head -1)" = "tags=$image:edge" ] || fail "pull request: $(tags pull_request 12/merge someone)"
# The real file has a VERSION it can read.
.github/scripts/kaku-image-tags.sh workflow_dispatch dev someone | grep -qE '^kaku=[0-9]+\.[0-9]+\.[0-9]+$' \
  || fail "no VERSION read from Server/kaku/kaku/__init__.py"
echo "kaku-image-tags: all passed"
