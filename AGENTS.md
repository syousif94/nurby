# Nurby — agent workflow

Project notes (architecture, build, conventions, status) are in `CLAUDE.md`. Read it first.

## When a change is done

1. **Build it.** Check that the app compiles before you commit:
   ```bash
   cd ios && xcodebuild -project Nurby.xcodeproj -scheme Nurby -configuration Debug \
     -destination 'generic/platform=iOS Simulator' -derivedDataPath ../build/dd build
   ```
   If you changed `crates/` or `vendor/`, run `scripts/build-xcframework.sh` first. If you changed
   `ios/project.yml` or added or removed Swift files, run `cd ios && xcodegen` first.
2. **Commit it** on the current branch, with a short message saying what changed
   (match the existing style: `Studio: …`, `Sketch: …`). Add a line to `CLAUDE.md`'s Status when
   the change is a feature or a behaviour worth knowing. Don't commit build output (`build/`,
   `target/`, `ios/NurbyCore.xcframework`, the generated Xcode project). Don't push, except
   as part of the Mac release below.
3. **Deploy it to SelfStore, if there is one.** SelfStore is the user's own app server on this Mac
   (see `../SelfStore/AGENTS.md` for its whole API). Skip this step, and say so, when it isn't running.
4. **Release the Mac app**: signed, notarized and published as a new GitHub release. See below.

## Deploy to SelfStore

Check it is running (no token is needed from this Mac):

```bash
curl -s -m 3 http://localhost:8765/api/info
```

No answer: there is no SelfStore here. Stop and say so. Otherwise find the project that builds this
repo (it is `nurby-nurby` on the user's Mac) and build it:

```bash
curl -s http://localhost:8765/api/projects | grep -o '"id" *: *"nurby[^"]*"'
curl -s -X POST http://localhost:8765/api/projects/nurby-nurby/build
```

If no project builds Nurby yet, register it (this builds it too):

```bash
curl -s -X POST http://localhost:8765/api/projects -H 'Content-Type: application/json' \
  -d "{\"path\": \"$PWD/ios/Nurby.xcodeproj\", \"scheme\": \"Nurby\", \"build\": true}"
```

SelfStore builds from the working copy on disk (it uses the local `NurbyCore.xcframework`), re-signs
for the registered devices and publishes the build. A build takes a few minutes. Wait for it, then
report the result:

```bash
curl -s http://localhost:8765/api/projects/nurby-nurby   # state: queued, building, signing, succeeded, failed
```

On `failed`, read `error` and `logTail` (full log: `GET /api/projects/nurby-nurby/log`), fix the
cause and build again. On `succeeded`, tell the user the version (`versionId`); it installs from the
SelfStore app or `https://<this-mac>.<tailnet>.ts.net:8767`.

`selfstore.yml` publishes `selfstore/Nurby.ipa` for other people's SelfStores that add this repo.
Refresh that file only when asked (`PATCH /api/projects/nurby-nurby` with `{"exportToRepo": true}`
copies each build there).

## Release the Mac app

The user wants every finished change released for the Mac, without being asked each time. This is standing permission to push
`main` and publish the release:

```bash
scripts/release-mac.sh "What changed, in a line or two for users"
```

It merges the current branch into `main`, has SelfStore build `Nurby-Mac`, sign it with Developer ID and notarize it, checks the result, publishes `Nurby.dmg` and
`Nurby.zip` as a GitHub release, then commits and pushes `site/latest.json`, which the website and the app's updater read.

- Every release is built from `main` with the latest working code in it. The script does this before it builds: it merges
  `origin/main` and `main` into the current branch, then moves `main` up to it. The user has approved that merge, so don't ask.
  Only release from a branch whose committed work is finished and builds. Never force-push.
- Before you run it, look for finished work on other branches (`git branch -a --no-merged main`, `git worktree list`). Merge what
  is clearly finished; leave out work in progress and tell the user what you left out.
- If a merge conflicts, the script stops before building. Resolve it, build and check the app again, then rerun. Also check the
  app again if the merge brought in code you hadn't built.
- Other agents may be working in this checkout. If `git status` shows changes that aren't yours, don't commit, stash or
  discard them, and don't release over them: say the release is waiting on them.
- Skip it, and say so, when nothing in the Mac app changed (docs, website or iPhone-only work), when SelfStore isn't running,
  or when the build or checks fail. Never publish an ad hoc or un-notarized build.
- One release per finished task, not per commit. It takes several minutes: run it in the background and wait for it.
- When it's done, give the user the version, build number and release link.
