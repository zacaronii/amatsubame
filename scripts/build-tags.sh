#!/bin/bash
# A Dev build's tags, so a release can find what each app's build came from. Sourced by
# upload-dev.sh; needs fail().
#
#   app_build_tag <App> <build>             prints the app's tag: miru-build-202612231400
#   tag_app_build <App> <build> <commit>    tags <commit> <app>-build-<build> and pushes it to origin,
#                                           with build-<build> the first time for this build
#
# build-<build> is the one tag per build that scripts/release.sh still reads while it releases all
# four apps together; the app tags are for releasing one app at a time.

app_build_tag() { printf '%s-build-%s' "$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')" "$2"; }

tag_app_build() {
  local app=$1 build=$2 commit=$3 tags=() tag
  git rev-parse -q --verify "refs/tags/build-$build" >/dev/null || tags+=("build-$build")
  tags+=("$(app_build_tag "$app" "$build")")
  for tag in "${tags[@]}"; do
    git tag "$tag" "$commit" || fail "couldn't tag $tag"
  done
  git push -q origin "${tags[@]}" || fail "couldn't push ${tags[*]}"
}
