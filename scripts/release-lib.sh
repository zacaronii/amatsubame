# Sourced by scripts/release.sh and scripts/release-status.sh, which release and report on one app at
# a time (scripts/tests/release-lib-test.sh tests these offline). Needs fail() and scripts/build-tags.sh.
#
#   build_commit <App> <build>        the commit <App>'s Dev build <build> came from
#   app_release_tag <App> <version>   the app's release tag: miru-0.7.0
#   last_release <App> <commit>       the app's newest release tag at or before <commit>: <app>-<version>,
#                                     or v<version> from when the four apps released together; nothing
#                                     before the first release
#   release_notes                     reads "<number><TAB><label,label…><TAB><title>" lines (one per PR)
#                                     and prints the notes, grouped as in .github/release.yml

build_commit() {
  local app=$1 build=$2 tag others
  tag=$(app_build_tag "$app" "$build")
  git rev-parse -q --verify "refs/tags/$tag^{commit}" && return
  # A build from before the per-app tags has only build-<build> (which doesn't say which apps it
  # had); one with them but not this app's didn't include the app.
  others=$(git tag -l "*-build-$build" | tr '\n' ' ')
  [ -z "$others" ] || fail "$app wasn't in build $build (no tag $tag; the build has ${others% })."
  git rev-parse -q --verify "refs/tags/build-$build^{commit}" \
    || fail "no tag $tag or build-$build: was that build uploaded with scripts/upload-dev.sh?"
}

app_release_tag() { printf '%s-%s' "$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')" "$2"; }

last_release() {
  local name
  name=$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')
  git describe --tags --abbrev=0 --match "$name-[0-9]*" --match 'v[0-9]*' "$2" 2>/dev/null || true
}

# The groups and left-out labels of .github/release.yml (the test checks they still match).
release_notes() {
  awk -F '\t' '
    BEGIN {
      split("chore test follow-up duplicate invalid wontfix", skip, " ")
      for (i in skip) left_out[skip[i]] = 1
      group["idea"] = 1; group["enhancement"] = 1; group["bug"] = 2
      group["polish"] = 3; group["perf"] = 3; group["accessibility"] = 3; group["documentation"] = 4
      title[1] = "Features"; title[2] = "Fixes"; title[3] = "Polish"; title[4] = "Docs"; title[5] = "Other"
    }
    {
      n = split($2, labels, ","); g = 5; out = 0
      for (i = 1; i <= n; i++) if (labels[i] in left_out) out = 1
      if (out) next
      for (i = 1; i <= n; i++) if ((labels[i] in group) && group[labels[i]] < g) g = group[labels[i]]
      lines[g] = lines[g] "- " $3 " (#" $1 ")\n"
    }
    END {
      first = 1
      for (g = 1; g <= 5; g++) if (g in lines) {
        printf "%s## %s\n%s", (first ? "" : "\n"), title[g], lines[g]; first = 0
      }
    }'
}
