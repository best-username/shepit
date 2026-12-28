#!/bin/bash
# The formula with real Homebrew: installs Shepit from a local tap built from this working tree,
# then brew test, an upgrade to a new version, uninstall, install again and reinstall. It uses
# /opt/homebrew for real (the keg, bin/call, bin/shepit-setup) and removes all of it at the end, but
# never runs shepit-setup: nothing in ~/Applications, ~/Calls or the models changes. ~5 min, by hand,
# not during a call. Homebrew installs any missing dependency (cmake for the build).
#   SHEPIT_TEST_SKIP_DEPS="uv whisper.cpp"  leaves those depends_on out of the test formula, when they
#   are installed but outdated here and you do not want brew to upgrade them (and their dependents).
set -euo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"
T="$(mktemp -d)"
TAP=shepit-test/local F=shepit-test/local/shepit
DIR="$(brew --repository)/Library/Taps/shepit-test/homebrew-local"
export HOMEBREW_NO_AUTO_UPDATE=1 HOMEBREW_NO_ANALYTICS=1 HOMEBREW_NO_ENV_HINTS=1
# GitHub's macOS runners set it; users do not, and the upgrade check below expects the old keg gone.
unset HOMEBREW_NO_INSTALL_CLEANUP
OPT="$(brew --prefix)/opt/shepit"
fail() { echo "FAIL: $*" >&2; exit 1; }
cleanup() {
  brew uninstall --force "$F" >/dev/null 2>&1 || true
  brew untap "$TAP" >/dev/null 2>&1 || true
  brew untrust --formula "$F" >/dev/null 2>&1 || true
  rm -rf "$T"
}
brew list --formula shepit >/dev/null 2>&1 && fail "a shepit formula is installed already: brew uninstall shepit first"
trap cleanup EXIT

# release <version>: this working tree as shepit-<version>.tar.gz, and the tap's formula pointing at it
# (a tap is a folder in Taps/; brew tap-new would also turn developer mode on).
release() {
  local tree sha
  tree="$(git -C "$HERE" stash create)"
  git -C "$HERE" archive --prefix="shepit-$1/" -o "$T/shepit-$1.tar.gz" "${tree:-HEAD}"
  sha="$(shasum -a 256 "$T/shepit-$1.tar.gz" | cut -d' ' -f1)"
  mkdir -p "$DIR/Formula"
  sed -e "s#^  url \".*\"#  url \"file://$T/shepit-$1.tar.gz\"#" -e "s#^  sha256 \"0*\"#  sha256 \"$sha\"#" \
    "$HERE/homebrew/shepit.rb" > "$DIR/Formula/shepit.rb"
  for d in ${SHEPIT_TEST_SKIP_DEPS:-}; do sed -i '' "s#^  depends_on \"$d\"\$#  \# test: $d skipped#" "$DIR/Formula/shepit.rb"; done
  grep -q "shepit-$1.tar.gz" "$DIR/Formula/shepit.rb" || fail "test formula: url not replaced"
}
plist() { /usr/libexec/PlistBuddy -c "Print :$1" "$OPT/Shepit.app/Contents/Info.plist"; }

# What a keg must hold whatever the version: the app pointing at the stable opt path, signed with the
# designated requirement that keeps the macOS permissions, not quarantined; the scripts; LocalVQE but
# none of the downloaded models; the commands.
check_keg() {
  [ "$(plist CFBundleIdentifier)" = local.callrecorder ] || fail "bundle id $(plist CFBundleIdentifier)"
  [ "$(plist CFBundleShortVersionString)" = "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$HERE/app/Info.plist")" ] \
    || fail "app version $(plist CFBundleShortVersionString)"
  [ "$(plist CallRecorderRepo)" = "$OPT/libexec" ] || fail "CallRecorderRepo $(plist CallRecorderRepo)"
  [ "$(plist ShepitHomebrew)" = "$OPT" ] || fail "ShepitHomebrew $(plist ShepitHomebrew)"
  codesign --verify --strict "$OPT/Shepit.app" || fail "signature does not verify"
  codesign -d -r- "$OPT/Shepit.app" 2>&1 | grep -qx 'designated => identifier "local.callrecorder"' || fail "designated requirement"
  ! xattr -p com.apple.quarantine "$OPT/Shepit.app" >/dev/null 2>&1 || fail "the app is quarantined"
  for f in process-call.sh install.sh build.sh call merge.py clean.py diarize.py fix-prompt.md summary-prompt.md \
      models/liblocalvqe.dylib models/localvqe-v1.4-aec-200K-f32.gguf; do
    [ -f "$OPT/libexec/$f" ] || fail "libexec/$f missing"
  done
  [ "$(ls "$OPT/libexec/models" | wc -l | tr -d ' ')" = 2 ] || fail "models in the keg: $(ls "$OPT/libexec/models")"
  [ -x "$(brew --prefix)/bin/call" ] && [ -x "$(brew --prefix)/bin/shepit-setup" ] || fail "call or shepit-setup not linked"
  grep -q "SHEPIT_HOMEBREW=\"$OPT\"" "$(brew --prefix)/bin/shepit-setup" && grep -q "$OPT/libexec/install.sh" "$(brew --prefix)/bin/shepit-setup" \
    || fail "shepit-setup: $(cat "$(brew --prefix)/bin/shepit-setup")"
  "$OPT/Shepit.app/Contents/MacOS/Shepit" --selftest | grep -qx "selftest: OK" || fail "selftest"
}

echo "== install 0.5 (fully qualified: trusts only this formula)"
release 0.5
brew install --build-from-source "$F" > "$T/install.log" 2>&1 || { tail -40 "$T/install.log"; fail "install"; }
if brew help trust >/dev/null 2>&1; then   # Homebrew 6+: tap trust
  grep -q "Trusted formula $F" "$T/install.log" || fail "install did not trust the formula by itself"
fi
grep -q "shepit-setup" "$T/install.log" || fail "no caveats"
check_keg
[ "$(readlink "$OPT")" = ../Cellar/shepit/0.5 ] || fail "opt -> $(readlink "$OPT")"
brew test "$F" > "$T/test.log" 2>&1 || { cat "$T/test.log"; fail "brew test"; }
# Permissions survive only while the designated requirement is the same as the installed app's.
if [ -d "$HOME/Applications/Shepit.app" ]; then
  [ "$(codesign -d -r- "$HOME/Applications/Shepit.app" 2>&1 | grep designated)" = "$(codesign -d -r- "$OPT/Shepit.app" 2>&1 | grep designated)" ] \
    || fail "designated requirement differs from ~/Applications/Shepit.app"
fi

echo "== upgrade to 0.5.1"
release 0.5.1
brew upgrade "$F" > "$T/upgrade.log" 2>&1 || { tail -40 "$T/upgrade.log"; fail "upgrade"; }
[ "$(readlink "$OPT")" = ../Cellar/shepit/0.5.1 ] || fail "after upgrade opt -> $(readlink "$OPT")"
[ ! -e "$(brew --prefix)/Cellar/shepit/0.5" ] || fail "old keg kept (upgrade cleanup off?)"
check_keg

echo "== uninstall, install again, reinstall"
brew uninstall "$F" > "$T/uninstall.log" 2>&1 || { cat "$T/uninstall.log"; fail "uninstall"; }
[ ! -e "$OPT" ] && [ ! -e "$(brew --prefix)/bin/shepit-setup" ] && [ ! -e "$(brew --prefix)/bin/call" ] || fail "uninstall left files"
brew install --build-from-source "$F" > "$T/install2.log" 2>&1 || { tail -40 "$T/install2.log"; fail "install again"; }
check_keg
brew reinstall --build-from-source "$F" > "$T/reinstall.log" 2>&1 || { tail -40 "$T/reinstall.log"; fail "reinstall"; }
check_keg

echo "test_homebrew: PASS"
