#!/bin/bash
# The tags .github/workflows/kaku-image.yml pushes Kaku's image with, from the event that ran it.
# Prints "tags=<image:tag,…>" and "kaku=<Kaku's version>" for $GITHUB_OUTPUT; tested by
# .github/scripts/kaku-image-tags-test.sh.
#
#   .github/scripts/kaku-image-tags.sh <event name> <ref name> <owner> [kaku/__init__.py]
#
# - release kaku-<version>: Kaku's own release. <version> must be kaku/__init__.py's VERSION; pushes
#   kaku-<version> and latest.
# - release v<version>: the four apps' releases up to 0.4.0 (suite version, kaku-<version>, latest).
#   App releases since (<app>-<version>, miru-0.7.0) don't run this: the workflow skips them, so
#   Kaku's image changes only when Kaku does.
# - anything else (run by hand, a pull request): edge.
set -euo pipefail
[ $# -ge 3 ] || { echo "usage: $0 <event name> <ref name> <owner> [kaku/__init__.py]" >&2; exit 2; }
event=$1 ref=$2 owner=$3 init=${4:-Server/kaku/kaku/__init__.py}
image="ghcr.io/$(tr '[:upper:]' '[:lower:]' <<<"$owner")/amatsubame-kaku"
kaku=$(sed -n "s/^VERSION = '\(.*\)'/\1/p" "$init")
[ -n "$kaku" ] || { echo "error: no VERSION in $init" >&2; exit 1; }
case "$event:$ref" in
  release:kaku-*)
    [ "${ref#kaku-}" = "$kaku" ] \
      || { echo "error: release $ref, but $init says Kaku is $kaku" >&2; exit 1; }
    tags="$image:kaku-$kaku,$image:latest" ;;
  release:v*) tags="$image:${ref#v},$image:kaku-$kaku,$image:latest" ;;
  release:*) echo "error: release $ref isn't Kaku's (kaku-<version>) or a v<version> one" >&2; exit 1 ;;
  *) tags="$image:edge" ;;
esac
echo "tags=$tags"
echo "kaku=$kaku"
