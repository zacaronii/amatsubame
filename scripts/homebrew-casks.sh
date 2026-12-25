# Sourced by upload-dev.sh, release.sh and scripts/tests/homebrew-casks-test.sh: the casks in the
# Homebrew tap (github.com/<owner>/homebrew-amatsubame). Needs fail().

# cask_list <cask ...> is a conflicts_with value: "a" for one cask; for more, a list with each cask
# on its own line, as brew style wants (Cask/ArrayAlphabetization):
#   [
#     "a",
#     "b",
#   ]
cask_list() {
  if [ $# = 1 ]; then
    echo "\"$1\""
  else
    local cask
    echo "["
    for cask in "$@"; do echo "    \"$cask\","; done
    echo "  ]"
  fi
}

# set_conflicts <cask.rb> <cask ...> makes the cask's conflicts_with list exactly those casks,
# replacing the one it has (a line, or a list over several lines up to its "  ]") or adding one
# above the first depends_on.
set_conflicts() {
  local cask=$1 line
  shift
  line="  conflicts_with cask: $(cask_list "$@")"
  if grep -q '^  conflicts_with cask: ' "$cask"; then
    LINE=$line awk '
      skip { if ($0 == "  ]") skip = 0; next }
      /^  conflicts_with cask: / { print ENVIRON["LINE"]; if ($0 ~ /\[$/) skip = 1; next }
      { print }' "$cask" >"$cask.new"
  else
    LINE=$line awk '!done && /^  depends_on /{print ENVIRON["LINE"]; done=1} {print}' "$cask" >"$cask.new"
  fi
  mv "$cask.new" "$cask"
}

# write_dev_cask <App> <tap folder> <zip> <version> points <app>@dev at this build's zip on the tap's dev
# release, and makes sure the release cask, the dev cask and a pinned backup (<app>@mpv for Miru's
# mpv build, docs/AETHER_PLAN.md) can't be installed together (they're the same app). The rest is
# copied from the release cask, so both describe the app the same way. <version> is that app's own
# (scripts/app-version.sh); needs $build and $tap_repo.
write_dev_cask() {
  local app=$1 tap=$2 zip=$3 version=$4 name cask release sha backup
  name=$(tr '[:upper:]' '[:lower:]' <<<"$app")
  release="$tap/Casks/$name.rb"
  cask="$tap/Casks/$name@dev.rb"
  [ -f "$release" ] || fail "$tap_repo has no Casks/$name.rb to copy the dev cask from."
  sha=$(shasum -a 256 "$zip" | cut -d' ' -f1)
  backup=()
  [ -f "$tap/Casks/$name@mpv.rb" ] && backup=("$name@mpv")
  {
    echo "cask \"$name@dev\" do"
    echo "  version \"$version,$build\""
    echo "  sha256 \"$sha\""
    echo
    echo "  url \"https://github.com/$tap_repo/releases/download/dev/$app-#{version.csv.first}-#{version.csv.second}.zip\""
    echo "  name \"$app (Dev)\""
    grep -E '^  (desc|homepage) ' "$release"
    echo
    echo "  # Each Dev build replaces the last one: brew upgrade --cask $name@dev."
    echo "  livecheck do"
    echo "    skip \"Dev builds come from scripts/upload-dev.sh\""
    echo "  end"
    echo
    echo "  conflicts_with cask: $(cask_list "$name" ${backup[@]+"${backup[@]}"})"
    grep -E '^  depends_on ' "$release"
    echo
    echo "  app \"$app.app\""
    echo
    # The zap stanza and its comment, however many lines the list takes, up to the cask's own end.
    awk '/^  # The setup the apps share|^  zap /{on=1} /^end$/{on=0} on' "$release"
    echo "end"
  } >"$cask"
  set_conflicts "$release" "$name@dev" ${backup[@]+"${backup[@]}"}
  # The backup isn't rewritten, but its list is kept in the same form.
  [ ${#backup[@]} = 0 ] || set_conflicts "$tap/Casks/$name@mpv.rb" "$name" "$name@dev"
}

# check_dev_cask_build <name> <build> reads the tap's <name>@dev cask on stdin (nothing if there's
# none yet) and stops if it already has a newer build than <build>: publishing an older build's zips
# (upload-dev.sh --homebrew-only) would roll the dev cask back. The same build can go up again. A
# cask whose build can't be read stops it too, so a format change doesn't let any build through.
check_dev_cask_build() {
  local cask current
  cask=$(cat)
  [ -n "$cask" ] || return 0
  current=$(sed -nE 's/^  version "[^,"]*,([0-9]{12})"$/\1/p' <<<"$cask" | head -1)
  [ -n "$current" ] || fail "can't read the build in $1@dev in the tap (no version \"<version>,<build>\" line); not publishing over it."
  [ "$current" -le "$2" ] \
    || fail "$1@dev in the tap is already build $current, newer than $2: publishing $2 would roll it back."
}

# tap_git <tap folder> <git args ...> runs git in the tap clone as the app repo's committer, so the
# tap's history gets the same (public) identity as this repo's, not a global one with the Mac's
# host name in it.
tap_git() {
  local tap=$1
  shift
  git -C "$tap" -c user.name="$(git config user.name)" -c user.email="$(git config user.email)" "$@"
}

# check_casks <cask.rb ...> stops before anything is pushed when a cask isn't valid Ruby, or when
# brew style (if Homebrew is installed) finds a problem: a broken cask stops every brew command
# that reads the tap.
check_casks() {
  local cask
  for cask in "$@"; do
    ruby -c "$cask" >/dev/null || fail "$cask isn't valid Ruby (ruby -c); not pushing the tap."
  done
  if command -v brew >/dev/null; then
    brew style "$@" >/dev/null || fail "brew style found problems in: $*; not pushing the tap."
  fi
}
