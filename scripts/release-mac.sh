#!/bin/zsh
# Builds Nurby for Mac through SelfStore (Developer ID, notarized), publishes it as a GitHub release
# and points the website (site/, nurby.sammyy.dev through Flare) and the app's own updater at it.
#
#   scripts/release-mac.sh ["Release notes"]
#
# Steps:
#   0. Merge the current branch and origin/main into main, so the release has all the committed work.
#   1. Regenerate the Xcode project and build Nurby-Mac in the SelfStore running on this Mac
#      (http://localhost:8765): archive, Developer ID signing, notarization, .dmg + .zip.
#   2. Check the result: stapled, accepted by Gatekeeper, no entitlements that need a profile.
#   3. Release Nurby.dmg / Nurby.zip on GitHub (tag v<version>-<build>), so
#      …/releases/latest/download/Nurby.dmg is always the newest build.
#   4. Write site/latest.json, commit and push. The site's download button and the Mac app's updater
#      (ios/Nurby/Updater.swift) both read https://nurby.sammyy.dev/latest.json.
#
# Set up signing in SelfStore ▸ Settings first. Needs `gh auth login` and ios/NurbyCore.xcframework
# (scripts/build-xcframework.sh).
#
# Env: SELFSTORE_URL (default http://localhost:8765), DRAFT=1 to create a draft release,
# DRY_RUN=1 to build, check and download only (no commits, pushes or releases).
set -euo pipefail
cd "${0:A:h}/.."
ROOT=$PWD
API=${SELFSTORE_URL:-http://localhost:8765}/api
NOTES=${1:-}
APP=Nurby
SCHEME=Nurby-Mac
XCODEPROJ=$ROOT/ios/Nurby.xcodeproj

say() { print -P "%F{cyan}==>%f $*"; }
die() { print -P "%F{red}error:%f $*" >&2; exit 1; }
json() { python3 -c "import json,sys; d=json.load(sys.stdin); print(eval(sys.argv[1]))" "$1"; }

# Brings main and this branch together before the build: merges origin/main and main into the current branch, then moves main up
# to it. The checkout stays on its branch. main is pushed only after the build and its checks pass (push_main).
merge_into_main() {
  BRANCH=$(git branch --show-current)
  [[ -n $BRANCH ]] || die "Check out a branch first (HEAD is detached)"
  local before=$(git rev-parse HEAD) from
  git fetch -q origin main || die "Couldn't fetch origin/main"
  for from in origin/main main; do
    git merge-base --is-ancestor $from HEAD && continue
    say "Merging $from into $BRANCH"
    git merge -q --no-edit $from || { git merge --abort 2>/dev/null; die "$from doesn't merge cleanly into $BRANCH. Merge it, check the app works, then release."; }
  done
  if [[ $BRANCH != main ]]; then
    say "Merging $BRANCH into main"
    git fetch -q . HEAD:main || die "Couldn't move main up to $BRANCH (is main checked out in another worktree?)"
  fi
  MERGED=$(git diff --name-only $before HEAD)
  COMMIT=$(git rev-parse HEAD)
}
push_main() {
  [[ $BRANCH == main ]] || git fetch -q . HEAD:main || die "main moved during the release; merge it and push by hand"
  git push -q origin main
}

if [[ ${DRY_RUN:-0} != 1 ]]; then
  command -v gh >/dev/null || die "Install the GitHub CLI: brew install gh"
  gh auth status >/dev/null 2>&1 || die "Run gh auth login first"
  REPO=$(gh repo view --json nameWithOwner -q .nameWithOwner) || die "No GitHub repo for this checkout (gh repo create)"
  # The release is tagged at HEAD, so what is built must be what is committed.
  [[ -z $(git status --porcelain -- . ':!site/latest.json') ]] || die "Commit your changes first: the release is tagged at HEAD."
fi
curl -sf "$API/info" >/dev/null || die "SelfStore isn't running at $API. Open SelfStore on this Mac."
if [[ ${DRY_RUN:-0} != 1 ]]; then
  merge_into_main
  if print -r -- $MERGED | grep -qE '^(crates|vendor)/|^Cargo'; then say "The merge changed the Rust core: rebuilding it"; scripts/build-xcframework.sh; fi
fi
[[ -d ios/NurbyCore.xcframework ]] || die "Build the Rust core first: scripts/build-xcframework.sh"
say "Generating the Xcode project"; (cd ios && xcodegen --quiet)

# 1. Find (or register) the SelfStore project for the Mac scheme, build it and wait.
MAC=$(curl -sf "$API/projects" | python3 -c '
import json,sys
print(next((p["id"] for p in json.load(sys.stdin) if p.get("name")==sys.argv[1] and p.get("fileName")=="Nurby.xcodeproj" and not p.get("repoId")), ""))' $SCHEME)
if [[ -z $MAC ]]; then
  say "Adding $XCODEPROJ ($SCHEME) to SelfStore"
  MAC=$(curl -sf -X POST "$API/projects" -H 'Content-Type: application/json' \
    -d "{\"path\":\"$XCODEPROJ\",\"scheme\":\"$SCHEME\",\"platform\":\"macos\"}" | json 'd["id"]') || die "Couldn't add $SCHEME to SelfStore"
fi
say "Building the Mac app ($MAC)…"
curl -sf -X POST "$API/projects/$MAC/build" >/dev/null || die "Couldn't start the build"
last=""
while true; do
  sleep 5
  P=$(curl -sf "$API/projects/$MAC") || continue
  state=$(print -r -- $P | json 'd.get("state","")')
  step=$(print -r -- $P | json 'd.get("step") or ""')
  [[ $step != $last ]] && { echo "   $step"; last=$step; }
  case $state in
    succeeded) break ;;
    failed|cancelled) die "Build $state: $(print -r -- $P | json 'd.get("error") or d.get("step")'). Log: $API/projects/$MAC/log" ;;
  esac
done
VERSION=$(print -r -- $P | json 'd.get("version") or ""')
BUILD=$(print -r -- $P | python3 -c 'import json,re,sys; m=re.search(r"\((\d+)\)", json.load(sys.stdin).get("step") or ""); print(m.group(1) if m else "")')
[[ -n $VERSION && -n $BUILD ]] || die "The build didn't report a version and build number"
[[ $(print -r -- $P | json 'd.get("notarized") is True') == True ]] || die "The build wasn't notarized (set up Developer ID signing in SelfStore ▸ Settings)"

# 2. Download the artifacts under stable names and check them.
OUT=build/release; rm -rf $OUT; mkdir -p $OUT/check
for kind in dmg zip; do
  apath=$(print -r -- $P | json "[a['path'] for a in d.get('artifacts') or [] if a['name'].endswith('.$kind')][0]")
  curl -sf "${API%/api}$apath" -o $OUT/$APP.$kind || die "Couldn't download the .$kind"
done
xcrun stapler validate $OUT/$APP.dmg >/dev/null || die "The dmg isn't stapled"
ditto -x -k $OUT/$APP.zip $OUT/check
CHECK=$OUT/check/$APP.app
xcrun stapler validate $CHECK >/dev/null || die "The app in the zip isn't stapled"
spctl -a -t exec $CHECK 2>/dev/null || die "Gatekeeper doesn't accept the app in the zip"
[[ $(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' $CHECK/Contents/Info.plist) == $BUILD ]] || die "The zip isn't build $BUILD"
# Developer ID without a provisioning profile: a restricted entitlement (push, iCloud) stops the app launching.
if codesign -d --entitlements - --xml $CHECK 2>/dev/null | grep -q 'aps-environment\|icloud'; then
  die "The app is signed with entitlements that need a provisioning profile (see ios/Nurby-Mac.entitlements)"
fi
rm -rf $OUT/check
if [[ ${DRY_RUN:-0} == 1 ]]; then say "Dry run: built $VERSION ($BUILD), notarized → $OUT"; exit 0; fi

# 3. Tag and release. Every release has its own tag, so the updater's zip link never changes under it.
TAG=v$VERSION-$BUILD
if [[ -z $NOTES ]]; then
  prev=$(git describe --tags --abbrev=0 2>/dev/null || true)
  if [[ -n $prev ]]; then range=("$prev..HEAD"); else range=(-20); fi
  NOTES=$(git log --pretty='- %s' $range | grep -v '^- Website: \|^- Repo: ' | head -30 || true)
fi
say "Releasing $TAG on $REPO"
push_main
gh release create $TAG $OUT/$APP.dmg $OUT/$APP.zip --target $COMMIT \
  --title "$APP $VERSION ($BUILD)" --notes "${NOTES:-$APP $VERSION}" ${DRAFT:+--draft}
git fetch -q --tags
if [[ ${DRAFT:-0} == 1 ]]; then say "Draft release made; the website still points at the last one."; exit 0; fi

# 4. Point the website and the updater at it.
cat > site/latest.json <<JSON
{
  "version": "$VERSION",
  "build": "$BUILD",
  "tag": "$TAG",
  "date": "$(date -u +%Y-%m-%dT%H:%M:%SZ)",
  "repo": "$REPO",
  "dmg": "https://github.com/$REPO/releases/download/$TAG/$APP.dmg",
  "zip": "https://github.com/$REPO/releases/download/$TAG/$APP.zip",
  "dmgSize": $(stat -f %z $OUT/$APP.dmg),
  "minimumSystemVersion": "26.0",
  "notarized": true
}
JSON
git add site/latest.json
git commit -q -m "Website: $APP $VERSION ($BUILD)" -- site/latest.json
push_main
say "Done: https://github.com/$REPO/releases/tag/$TAG"
say "Website: https://nurby.sammyy.dev (Flare deploys site/ in a moment)"
