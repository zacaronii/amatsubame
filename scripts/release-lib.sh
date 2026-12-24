# Sourced by scripts/release.sh and scripts/release-status.sh, which release and report on one app at
# a time (scripts/tests/release-lib-test.sh tests these offline). Needs fail() and scripts/build-tags.sh.
#
#   build_commit <App> <build>        the commit <App>'s Dev build <build> came from
#   app_release_tag <App> <version>   the app's release tag: miru-0.7.0
#   last_release <App> <commit>       the app's newest release tag at or before <commit>: <app>-<version>,
#                                     or v<version> from when the four apps released together; nothing
#                                     before the first release
#   title_apps <title>                the apps a PR's title names ("Bug: Kiku, Yomu – …"; "All apps" is
#                                     all four; the old Reader/Player/Extension count; Kaku is no app),
#                                     one per line; fails when the title names none or an unknown one
#   pr_touches <App> <title> <commit> <root>   whether the PR is <App>'s: by its title when that names
#                                     apps, else by scripts/ci-affected.py's map of what <commit> changed
#                                     (read with <root>'s layout)
#   blocks_app <App> <title>          whether a "blocks release" issue stops <App>'s release: when its
#                                     title names apps, only theirs; otherwise every app's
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

title_apps() {
  local title=$1 names name apps=()
  # "<Prefix>: <apps> – <what>" (CLAUDE.md ▸ Issues).
  [[ "$title" =~ ^[A-Za-z]+:\ (.+)\ –\  ]] || return 1
  names=${BASH_REMATCH[1]}
  names=${names//, /,}
  names=${names// and /,}
  local IFS=,
  for name in $names; do
    case "$name" in
      "All apps") apps+=(Yomu Miru Kiku Hiku) ;;
      Yomu|Reader) apps+=(Yomu) ;;
      Miru|Player) apps+=(Miru) ;;
      Kiku) apps+=(Kiku) ;;
      Hiku|Extension) apps+=(Hiku) ;;
      Kaku) ;;
      *) return 1 ;;
    esac
  done
  [ ${#apps[@]} = 0 ] || printf '%s\n' "${apps[@]}"
}

# The apps scripts/ci-affected.py says a commit's changes (against its first parent) touch.
map_apps() {
  python3 -I scripts/ci-affected.py --root "$2" --base "$1^1" --head "$1" 2>/dev/null \
    | sed -n 's/^apps=//p' | tr -d '[]" ' | tr ',' '\n'
}

pr_touches() {
  local app=$1 title=$2 commit=$3 root=$4 named
  if named=$(title_apps "$title"); then
    grep -qx "$app" <<<"$named"
  else
    map_apps "$commit" "$root" | grep -qx "$app"
  fi
}

blocks_app() {
  local named
  named=$(title_apps "$2") || return 0
  grep -qx "$1" <<<"$named"
}

# Miru's player UI tests that need local media (scripts/make-test-media.sh): the media variables for
# the folder <dir>, one per line, or an error naming what's missing. Miru's release check always runs
# them, since the pull-request checks skip them when only shared code (Core, which PlayerKit uses) changed.
player_media_env() {
  local dir=$1 file
  for file in video.mp4 chapters.mp4 english.srt; do
    [ -f "$dir/$file" ] || { echo "no $file in $dir: run scripts/make-test-media.sh (or set CI_PLAYER_MEDIA)" >&2; return 1; }
  done
  printf '%s\n' "TEST_RUNNER_UITEST_PLAYER_VIDEO=$dir/video.mp4" "TEST_RUNNER_UITEST_PLAYER_AUDIO_VIDEO=$dir/video.mp4" \
    "TEST_RUNNER_UITEST_PLAYER_CHAPTERS_VIDEO=$dir/chapters.mp4" "TEST_RUNNER_UITEST_PLAYER_ENGLISH_FILE=$dir/english.srt"
}

# Those tests in the tree <tree>: -only-testing:MiruUITests/<Class> for each test file that reads one of
# the variables, one per line. Fails when none does (the tests moved: update this).
player_media_tests() {
  local found
  found=$(grep -lE 'UITEST_PLAYER_(VIDEO|AUDIO_VIDEO|CHAPTERS_VIDEO|ENGLISH_FILE)"' "$1"/MiruUITests/*.swift 2>/dev/null |
    sed -E 's|.*/([^/]+)\.swift$|-only-testing:MiruUITests/\1|' | LC_ALL=C sort)
  [ -n "$found" ] || { echo "no Miru UI test in $1 reads the player media variables" >&2; return 1; }
  printf '%s\n' "$found"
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
