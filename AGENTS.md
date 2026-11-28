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
   `target/`, `ios/NurbyCore.xcframework`, the generated Xcode project). Don't push unless asked.
3. **Deploy it to SelfStore, if there is one.** SelfStore is the user's own app server on this Mac
   (see `../SelfStore/AGENTS.md` for its whole API). Skip this step, and say so, when it isn't running.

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
