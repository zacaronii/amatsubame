#!/bin/bash
# Tests scripts/homebrew-casks.sh offline: write_dev_cask copies a one-line and a multi-line zap whole
# and keeps a pinned backup cask in the conflicts (lists of casks one per line, as brew style wants;
# an older one-line list is replaced whole), each app's dev cask carries that app's own version
# (no shared $version: upload-dev.sh sets none), check_dev_cask_build stops a build older than the
# tap's dev cask, and check_casks stops on a cask Ruby can't read.
#
#   scripts/tests/homebrew-casks-test.sh
#
# With Homebrew installed, check_casks also runs `brew style` on these casks, which catches what a
# newer Homebrew rejects (a list of casks on one line, Cask/ArrayAlphabetization). To test the rest
# without Homebrew, leave brew off PATH: PATH=/usr/bin:/bin scripts/tests/homebrew-casks-test.sh
set -euo pipefail
cd "$(dirname "$0")/../.."
fail() { echo "error: $*" >&2; exit 1; }
. scripts/homebrew-casks.sh

work=$(mktemp -d "${TMPDIR:-/tmp}/homebrew-casks-test.XXXXXX")
trap 'rm -rf "${work:?}"' EXIT
tap="$work/tap"
mkdir -p "$tap/Casks"
build=202601010000 tap_repo=example/homebrew-amatsubame
printf 'zip' >"$work/App.zip"
sha=$(shasum -a 256 "$work/App.zip" | cut -d' ' -f1)

release_cask() { # <name> <App> <zap lines>
  cat <<EOF
cask "$1" do
  version "1.2.0"
  sha256 "0000"

  url "https://example.com/$1.zip"
  name "$2"
  desc "Something"
  homepage "https://amatsubame.com/$1/"

  livecheck do
    url :url
    strategy :github_releases
  end

  depends_on arch: :arm64
  depends_on macos: :tahoe

  app "$2.app"

  # The setup the apps share (group.com.amatsubame) stays: the other Amatsubame apps use it.
$3
end
EOF
}
one='  zap trash: "~/Library/Containers/com.amatsubame.one"'
many='  zap trash: [
    "~/Library/Containers/com.amatsubame.many",
    "~/Library/Containers/com.amatsubame.many.extension",
  ]'
release_cask one One "$one" >"$tap/Casks/one.rb"
release_cask many Many "$many" >"$tap/Casks/many.rb"

for app in One Many; do
  name=$(tr '[:upper:]' '[:lower:]' <<<"$app")
  ver=1.2.3; [ $name = many ] && ver=4.5.6
  write_dev_cask "$app" "$tap" "$work/App.zip" "$ver"
  zap=$one; [ $name = many ] && zap=$many
  expected=$(cat <<EOF
cask "$name@dev" do
  version "$ver,202601010000"
  sha256 "$sha"

  url "https://github.com/example/homebrew-amatsubame/releases/download/dev/$app-#{version.csv.first}-#{version.csv.second}.zip"
  name "$app (Dev)"
  desc "Something"
  homepage "https://amatsubame.com/$name/"

  # Each Dev build replaces the last one: brew upgrade --cask $name@dev.
  livecheck do
    skip "Dev builds come from scripts/upload-dev.sh"
  end

  conflicts_with cask: "$name"
  depends_on arch: :arm64
  depends_on macos: :tahoe

  app "$app.app"

  # The setup the apps share (group.com.amatsubame) stays: the other Amatsubame apps use it.
$zap
end
EOF
)
  diff <(echo "$expected") "$tap/Casks/$name@dev.rb" || fail "$name@dev.rb isn't the expected cask"
  grep -q "conflicts_with cask: \"$name@dev\"" "$tap/Casks/$name.rb" || fail "$name.rb doesn't conflict with $name@dev"
  # A second build doesn't add the conflict again.
  write_dev_cask "$app" "$tap" "$work/App.zip" "$ver"
  [ "$(grep -c "conflicts_with cask: \"$name@dev\"" "$tap/Casks/$name.rb")" = 1 ] || fail "$name.rb got the conflict twice"
done
check_casks "$tap"/Casks/*.rb

# A pinned backup (like miru@mpv) joins both casks' conflicts, as one list that a later build keeps.
cat >"$tap/Casks/one@mpv.rb" <<'EOF'
cask "one@mpv" do
  version "1.1.0,202501010000"
  sha256 "0000"

  url "https://example.com/one-mpv.zip"
  name "One (mpv)"
  desc "Something"
  homepage "https://amatsubame.com/one/"

  livecheck do
    skip "Pinned backup"
  end

  conflicts_with cask: ["one", "one@dev"]
  depends_on arch: :arm64
  depends_on macos: :tahoe

  app "One.app"
end
EOF
# conflicts <cask.rb>: its conflicts_with stanza, however many lines it takes.
conflicts() {
  awk 'list { print; if ($0 == "  ]") exit; next }
       /^  conflicts_with / { print; if ($0 ~ /\[$/) list = 1; else exit }' "$1"
}
list() { printf '  conflicts_with cask: [\n'; printf '    "%s",\n' "$@"; printf '  ]\n'; }
for build in 1 2; do
  write_dev_cask One "$tap" "$work/App.zip" 1.2.3
  [ "$(conflicts "$tap/Casks/one@dev.rb")" = "$(list one one@mpv)" ] \
    || fail "one@dev.rb doesn't conflict with exactly one and one@mpv (build $build): $(conflicts "$tap/Casks/one@dev.rb")"
  [ "$(conflicts "$tap/Casks/one.rb")" = "$(list one@dev one@mpv)" ] \
    || fail "one.rb doesn't conflict with exactly one@dev and one@mpv (build $build): $(conflicts "$tap/Casks/one.rb")"
  [ "$(conflicts "$tap/Casks/one@mpv.rb")" = "$(list one one@dev)" ] \
    || fail "one@mpv.rb doesn't conflict with exactly one and one@dev (build $build): $(conflicts "$tap/Casks/one@mpv.rb")"
done
grep -qx '  conflicts_with cask: "many@dev"' "$tap/Casks/many.rb" || fail "many.rb picked up one's backup"
check_casks "$tap"/Casks/*.rb

# --homebrew-only never rolls a dev cask back: a newer build there stops it, and so does a cask whose
# build can't be read; the same or an older one (or no cask yet) doesn't.
dev_cask() { printf 'cask "one@dev" do\n  version "1.2.3,%s"\n  sha256 "0000"\nend\n' "$1"; }
refusal=$( (check_dev_cask_build one 202612251207 < <(dev_cask 202612251300)) 2>&1) \
  && fail "check_dev_cask_build let build 202612251207 replace the newer 202612251300"
grep -q 'roll it back' <<<"$refusal" || fail "check_dev_cask_build didn't say why it stopped: $refusal"
for current in 202612251207 202612240036; do
  (check_dev_cask_build one 202612251207 < <(dev_cask $current)) \
    || fail "check_dev_cask_build stopped build 202612251207 over $current"
done
(check_dev_cask_build one 202612251207 </dev/null) || fail "check_dev_cask_build stopped with no dev cask yet"
# A cask whose build can't be read stops it too, rather than letting any build through.
refusal=$( (check_dev_cask_build one 202612251207 <<<'cask "one@dev" do
  version  "1.2.3,202612251300"
end') 2>&1) && fail "check_dev_cask_build let a build through over a cask whose build it couldn't read"
grep -q "can't read" <<<"$refusal" || fail "check_dev_cask_build didn't say why it stopped: $refusal"

# The cask the old grep wrote: the list's first line only.
release_cask broken Broken '  zap trash: [' >"$tap/Casks/broken.rb"
if (check_casks "$tap/Casks/broken.rb") 2>/dev/null; then fail "check_casks passed a cask with an unclosed list"; fi

# Tap commits carry this repo's identity, whatever the global one is.
git -C "$tap" init -q
tap_git "$tap" add Casks
HOME="$work" tap_git "$tap" commit -q -m test
[ "$(git -C "$tap" log -1 --format='%an <%ae>')" = "$(git config user.name) <$(git config user.email)>" ] \
  || fail "tap_git didn't commit as this repo's identity"

echo "homebrew-casks: all passed"
