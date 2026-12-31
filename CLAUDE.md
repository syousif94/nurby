# Nurby — agent notes

Nurby is an iPad/iPhone parametric CAD app: an agentic chat interface plus touch sketching,
on top of the open-source SolidCraft Rust kernel (github.com/tangency-labs/solidcraft,
MIT OR Apache-2.0).

- Design spec: https://claude.ai/artifact/MUyGvmUUCU3p2DkCwX2KCW
- Mockups (Day + Nord): https://claude.ai/artifact/8jN5mDzxMKrgy5T3rjwmUR

After each change: build, commit, deploy to SelfStore if it is running here, and release the Mac app (see `AGENTS.md`).

## Architecture (keep to this)
- `vendor/solidcraft` — SolidCraft, vendored whole as a git submodule (github.com/tangency-labs/solidcraft).
  It is the kernel, the engine (`Session::execute`, dotted command ids) and the MCP tool layer.
- `crates/nurby-core` — Rust, exported to Swift with UniFFI. `Studio` = one open design: a headless
  SolidCraft session behind SolidCraft's own in-process MCP `Server` (tools, instructions, argument
  checks, path scope = `DesignModel.filesDir`: the app's Documents folder on iPhone/iPad, ~/Documents/Nurby on the Mac). All calls run on one worker thread (SolidCraft's
  session is single-threaded). Exposes `tools_json`, `call_tool`, `execute`, `inspect_json`, `meshes`; apart from the studio, `read_drawing` (DXF / DWG viewer, below).
  Swift never holds kernel pointers.
- `crates/uniffi-bindgen` — generates the Swift bindings (UniFFI 0.32, proc-macro style).
- `ios/` — SwiftUI app (XcodeGen spec in `ios/project.yml`, iOS 26, Liquid Glass):
  SceneKit viewport (`ViewportView`, full-bleed but extended past the left screen edge by the sidebar's width so its centre is the middle of the open area), the operations bar
  (or sketch bar) at the bottom left, and one right sidebar (`StudioView.sidebar`): the editor (drawer
  with features / parameters, undo, export; or a `FeaturePanel` with a back button, both inside one glass
  panel so only the content slides) above the agent
  panel with its composer (`AgentComposer`) built in. Each is a fixed 80% of the sidebar's height
  (`sidePanelShare`, not resizable), so the sidebar scrolls; the sidebar's left edge drags sideways to slide it
  off, and it is pulled back from the right screen edge. There is no sheet: an upright iPhone uses the bottom dock (below); on narrow screens the show-sidebar button sits above the tools. Hidden panels slide past the safe area. Composer: model menu (recent/suggested, "All models…" = Settings), image "+"
  (pen markup, snapshot of view, photos, files). Pen markup (`MarkupView`, PencilKit) freezes a
  `ViewportHandle` snapshot, draws over it, and attaches the cropped composite. Manual modelling (`SketchEditor.swift`, `FeaturePanel.swift`,
  `OperationsBar.swift`) calls the same SolidCraft engine commands (`sketch.*`, `solid.*`) through
  `DesignModel`; while a sketch is open the viewport camera goes orthographic onto its plane and a
  SwiftUI Canvas + UIKit gesture layer draw on top, in sketch mm.
- The agent (`AgentSession`) is Claude through the Claude API (`Anthropic.swift`, raw HTTP Messages API,
  Anthropic API key), any tool-calling OpenRouter model (`OpenRouter.swift`), or Intelligram (`AIProxy.swift`: the same
  OpenRouter client at `{host}/api/v1` with a key from signing in by email), chosen per `Provider`
  in Settings or the composer's model menu; each provider has its own Keychain key, model and recents.
  History is kept in OpenAI chat format; `Anthropic` converts it per request and keeps Claude's raw
  content blocks (thinking included) on the assistant message as `_anthropic` to send back unchanged
  (`_`-prefixed keys are stripped for OpenRouter). The agent calls exactly SolidCraft's MCP tools. No private agent API: the UI runs the same engine commands.

- Mac (`StudioView.split`, window wider than tall and at least 760 pt wide): the editor is down the left side, from the top of the window
  to just above the tools, which sit centred along the bottom. It hides (`showSidebar`; a glass button top left brings it back) and its
  inner edge drags to set its width (`macDrawerWidth`, `widthHandle`). The agent is a Chat button in the bottom right corner, above the
  tools' row, that morphs into the chat (`HoverChat`, half the window's height; same struct in Traces) on hover and shrinks when the
  pointer leaves; a turn starting (`busy`), a click or `revealAgent` pins it open until the header's chevron hides it, and a draft or an
  open menu keeps it from closing. Its left side drags to set the width (`macChatWidth`). Panels use the Mac window's corner radius there
  (`Theme.panelRadius` 16, measured on macOS 27; 40 on iPhone and iPad). The drawer's sections are
  `GlassTabs` (`Theme.swift`, same in Traces), not a segmented picker.
- Mac window (`HiddenTitleBar` in NurbyApp.swift): no title, and an empty unified toolbar whose only job is to move the window's
  buttons in from the corner, into the editor's rounded panel (the panel keeps `windowButtons` clear at its top). The main window's
  buttons use `FlatButtonStyle` (label only, tinted): the Mac's default draws a grey button behind every `Button`, wider than its label.
- Test copies on the Mac: a rebuilt (re-signed) copy makes macOS ask again for the Documents folder and hangs at launch until it is
  answered; `open -n Nurby.app --env CFFIXED_USER_HOME=<scratch folder>` runs it on a folder of its own instead.

## Build
- Toolchain: `rust-toolchain.toml` (Rust 1.99.1, as SolidCraft pins), iOS + Mac Catalyst targets included.
- Mac app: scheme `Nurby-Mac` builds the same app with Mac Catalyst (not sandboxed, signed ad hoc like Traces' Mac app):
  `xcodebuild -project Nurby.xcodeproj -scheme Nurby-Mac -destination 'platform=macOS,variant=Mac Catalyst' -derivedDataPath ../build/dd build`
- Mac release: `scripts/release-mac.sh ["notes"]` has SelfStore build `Nurby-Mac` with Developer ID and notarize it, releases
  `Nurby.dmg` / `Nurby.zip` on GitHub (tag `v<version>-<build>`) and writes `site/latest.json` (Flare serves `site/` at
  nurby.sammyy.dev). `DRY_RUN=1` builds and checks only. `Nurby-Mac.entitlements` is empty on purpose (no push on the Mac).
- Mac updates (`Updater.swift`, Catalyst only): reads nurby.sammyy.dev/latest.json at launch and every six hours, downloads a
  newer build's zip from the GitHub release, checks it is this app signed by the same Developer ID team, and swaps it in on
  quit or Restart to Update; one still staged at the next launch goes in then (Settings ▸ Updates, app menu ▸ Check for Updates…). No AppKit/`Process` in Catalyst: `posix_spawn`, UIKit alerts.
  Test with `-updateFeed <url> -updateBuild <n> -updateRestart`.
- Rust tests: `cargo test -p nurby-core` (first build compiles all of SolidCraft: ~10 min, several GB).
- iOS framework + bindings: `scripts/build-xcframework.sh`
- Xcode project: `cd ios && xcodegen && open Nurby.xcodeproj`

## Conventions
- No unsaved state: every transaction is persisted as it happens; versions are named checkpoints.
- Parameters are SolidCraft's (unit-aware expressions); names are snake_case.
- Colors: system blue for actions and the agent, cyan for free geometry, green for selected faces,
  orange for selected edges, red for conflicts; selected list rows are a ~6% neutral tint. Squircle corners (`.continuous`).
- Layers rows are single-line (34 pt iPad / 40 pt iPhone) with an eye toggle, never checkboxes.

## Status
Done: SolidCraft builds for iOS and runs in-process; the agent models through its MCP tools; the
viewport shows display meshes (SceneKit); features, parameters, undo/redo and STEP/STL/3MF export work.
Designs autosave after every change to Documents/Designs/*.sc (visible in the Files app) and the last
one is offered on the start page (recent designs with thumbnails, new, import, start-with-a-prompt).
Thumbnails are only drawn from a fully built timeline (not while a sketch or earlier step is open, `partlyBuilt`);
a missing one is redrawn the next time the design is open and whole.
Tapping a face or edge selects it (SolidCraft `select.set`, green highlight, chip in the composer) and
the agent gets the selection with the next message.
Manual modelling: new sketch on XY/XZ/YZ or a picked face, line/rectangle/circle tools with snapping,
select, dimension (value, expression or `name = value`), delete; extrude/revolve/fillet/chamfer/shell
panels; edit/rename/delete features and add/delete parameters from the drawer. Designs can be renamed
from the start page. A parametric "Demo plate" is seeded once on first launch (an ordinary design).
The agent accepts pictures (OpenAI multipart content, JPEG ≤1568 px): pen markup of the view, view
snapshots, photos and image files, shown as thumbnails in the composer and the transcript.
Tapping a feature row opens its panel in the sidebar; while editing, the faces the feature made are
tinted blue (`DesignModel.focus` → `affected`, from topology names).
Agent chats are saved to Application Support/Chats/*.json after each turn (and at each step with Intelligram; pictures dropped); an empty
chat lists that design's chats above the input (`AgentSession.chats(for:)`, by design name; `DesignModel.onRename` moves them with a rename). The panel's header says "Chat": back chevron to the list while a chat is open (off while a turn runs), then cost, new chat and settings; no history menu.
The last design is remembered by file name (the app container path changes on reinstall/update).
Feature editing: double-tap or "Edit…" on an extrude/revolve/fillet/chamfer/shell row loads
`timeline.inspect` (inputs `dN` → `parameters.change`; operation/direction/edges → `timeline.edit`).
Feature panels preview live: `DesignModel.beginPreview` takes an `edit.checkpoint`, each change (350 ms
debounce) rewinds to it and re-runs the edit (`preview`), and `endPreview(commit:)` rewinds and applies once
(one undo step) or just rewinds on Cancel. Fillets/chamfers (new and edited) preview too: the panel holds their
edges as points (`edgePoints`, sent as `solid.fillet/chamfer {edges}`), since each rebuild clears the selection.
Values that don't build turn the field red (`FeaturePanel.invalid`) instead of showing the kernel's error.
Rollback bar: a gripper row in the feature list at the timeline marker (`timeline.roll_to`); dragging it
previews live, rows past it dim, release commits one undoable step; "Roll back to here" in the row menu.
The list ends with a spacer (the bar's height when it sits at the end, plus 16 pt) so the bar can always scroll into view.
Versions (`Versions.swift`, `VersionsView.swift`): the design file is always the current branch's
workspace; `Designs/.<name>.versions/` holds `index.json`, version files and parked branch workspaces.
Save version, view (read-only, autosave off) / restore (saves "Before restoring" first), branch from now
or a version, switch, compare (features + parameters by expression), merge into main (main takes the
branch's design; SolidCraft can't combine timelines). The agent saves a version after each turn that
changed the design (author "Agent"). Tapping a face/edge highlights the features that made it
(parsed from `model.faces`/`model.edges` topology names, `F<id>` = timeline feature id).
The sketcher shows dimensions from `sketch.inspect` constraints (lengths, ⌀/R, distances and angles
between two items; tap to change the parameter). Select picks points (ends, centres, origin) before
curves; any two picked items get a dimension (`sketch.dimension {entities}`, SolidCraft picks the kind), H/V glyphs, and read-only grey placement labels for `fixed_by` points. The viewport
reports its real size through `SizedSCNView.onResize` so the sketch canvas and camera line up.
When the window is taller than wide (iPad / Duo upright) the editor and agent sit side by side along
the bottom under the tools (`StudioView.dock`; top edge or the tools above it drag up/down to resize (a drag that starts on a tool doesn't run it; the tools hide while the keyboard is up), `dockSplit` in AppStorage, or
down to hide); the viewport then extends past the top edge so its centre is the open area's middle.
The studio hides the status bar (iPhone Duo puts it down the side in landscape), but the closed Duo held
with the camera on the right keeps a safe-area strip there anyway, so the side sidebar ignores the trailing
safe area and runs to the screen edge; only the agent's composer/intro keeps clear of the camera
(`StudioView.cameraStrip` → `AgentPanel.cameraClearance`; Traces' StudioWorkspace does the same). Beside the sidebar the tools ignore the leading inset and run to the left screen edge (a camera on that side sits at the strip's top). Docked (upright), the tools ignore the side insets and run under the camera's strip, edge to edge. What is selected: with the side sidebar, a floating `SelectionPanel` (top left) lists it with ✕ / Clear; on small screens (`narrow`) with the bottom dock, a Selected panel that is always there (empty: how to select) starts the dock's row (`dockSelected`); on larger ones with the bottom dock, a `SelectionPill` (SelectionViews.swift) sits right of the operations bar (the bar narrows to make room): open by default (and again for each new selection) as a card listing the picks with Clear and a fold chevron, growing up from the tools' row; folded, a pill as tall and round as the bar with kind icons + a count (tap opens, hold clears). Hidden in a sketch or feature panel. Feature panels list the selection themselves and select what the feature applies to: a fillet/chamfer lists its edges as `StoredEdgeRow`s with ✕ (seeded from the selection or the stored edges; tapping an edge in the view adds or removes it) and tints the faces it makes; an extrude keeps its to/from faces selected (`DesignModel.selectFaces(at:)`, re-run after each preview rebuild) and lists other picks under "Selected".
The extrude panel exposes SolidCraft's extent: operation (add/cut/intersect/new), one side / flipped /
symmetric / two sides, end at distance / through all / to face (+ offset), start at sketch / offset /
from face, taper, thin wall; faces go into slots via "Pick". The shell panel lists its faces (`PickList`) with ✕. Extrude edits map extent fields to their `dN` inputs
(`parameters.change`) and set the rest via `timeline.edit` (null clears).
While a sketch or feature panel is open the agent shrinks to its composer (`AgentPanel.collapsed`; only in the stacked side sidebar, never in the bottom dock, `agentCollapsed`); feature-panel choices (operation, direction, end, start, wall side) are pop-up menu rows (`FeaturePanel.menu`); feature
panels pin Back / ✕ / ✓ in a header (`safeAreaBar` + hard scroll edge effect, so the form blurs under it) and the step's name is a field in the title (renamed with `timeline.rename` on ✓, after the change); the sketch bar has ✕ (cancel) and ✓ (finish) at opposite ends. Leaving a sketch that changed (✕, back, a tap on the sidebar) always asks Save Changes / Discard Changes / Cancel (`StudioView.leaveSketch`; "changed" = `DesignModel.sketchEdited`, the sketch vs. `sketchBaseline` taken when it opened); an unchanged one just closes. The drawer's back button stays live under the sketch lock and goes home after the answer.
Sketcher extrude: with Select, a tap away from any point/curve inside a closed region picks it (blue fill; `DesignModel.sketchRegions` of the open sketch, held as tap points in `SketchController.regionTaps` since indices change as the sketch is edited); a pinned Extrude button then saves the sketch and opens a new extrude panel on those regions (`pendingExtrude`).
The viewport drives its own camera (`ViewportView.Coordinator`: turntable orbit with inertia, two-finger pan, pinch zoom); `NavigationGizmo` (top right, Blender-style axes) taps to axis views, drags to orbit, holds to look square onto the selected face (or the face mid-view). In a sketch, a second finger cancels the stroke and pans.
Sketcher constraints: Select also picks line midpoints (diamonds) and the sketch's X/Y axes; the link menu offers
the constraints that fit the picks (coincident, on line / at middle, on circle / at centre, H/V, level, parallel,
perpendicular, collinear, equal, tangent, concentric, symmetric, fix) as `sketch.constraint.*`, drawn as small glyphs
(∥ ⊥ = T M ◎ ⇋). A midpoint operand is `{"midpoint": lineId}` (`"mid:lN"` for `sketch.dimension`). The dashed-square
toggle draws construction geometry (`construction:true`; circles via `sketch.construction` afterwards) and
"Make construction" flips picks. The Project tool (cube) taps a model edge/face into the sketch as construction
(`sketch.project`, purple); a 4-line face also gets a construction diagonal whose middle is the face centre.
Other sketches (`DesignModel.sketches`, built part of the timeline) are drawn on their planes in 3D (`ViewportView.sketchNode`);
with Project they also show flattened onto the open sketch as dashed purple (`Sketch.references`) and a tap brings
one in (`sketch.project {sketch, curve}`). The sketch bar's tools scroll (`ViewThatFits`) between the pinned ✕ and ✓ (Done for a line chain, Delete when something is picked, and Extrude are pinned too). A sketch opens on Select (first in the bar), and tapping the tool that's on goes back to Select (`SketchController.choose`). Both bars'
controls are plain buttons with the name under the icon (`BarLabel` / `OpButtonStyle` in OperationsBar.swift; no popups); a drag up or down on a bar resizes the dock and blocks them (`blocked`). While a keyboard is up both bars hide and the canvas slides up (`StudioView.keyboardLift`).
New sketch and Add shape are plain tools that open a chooser popover (`ChooserList`); with exactly one face selected, New sketch
starts on it without asking (the chooser opens if that fails, e.g. a curved face).
Sketch hints and errors sit above the bar (measured offset), never over it, and the Project hint ignores touches.
Snapping (`SketchController.snap`): existing points (ids) > line midpoints (`"mid:<line>"`, held there) > on a curve
(`"on:<curve>:x,y"`, held on it) > lined up with another point's x/y (dotted orange guides) > grid; an orange marker and
label show the snap. Snaps also run along lines' extensions past their ends (and where an extension meets an alignment or another extension),
and every point on the snapped x/y gets a guide. Each new snap ticks a haptic, and what it
snapped to sticks: `Snap.ties` (level / upright with the first point that has an id, on an extended line) are applied
to the new points after drawing by `DesignModel.drawTied` (best effort; refused ties are skipped). Holding a finger still (0.3 s) places one point
at a time: it slides with a crosshair, lifting places it (line ends, a rectangle's corners / circle's centre then rim via
`SketchController.anchor`; taps do the same two steps). The drawer's undo stays usable in a sketch (the sketch lock leaves it
clear) and first steps back an unfinished line chain (`undoPending`). Back to the start page is a glass circle top left in the
side layout, in the drawer header when docked. The Point tool places `sketch.point`. Lines go in with `infer:true` (exactly level/upright → H/V).
Extrude regions: the extrude panel lists the sketch's regions (`Studio::sketch_regions` in nurby-core samples
SolidCraft's exact `Region2` boundaries; overlaps split into separate regions) and draws them on the sketch plane
in the view (`ViewportView.regionsNode`); tapping in the view or the list picks them (blue) and sends
`profiles:[i], exact_regions:true` (edits: `timeline.edit profiles {type:"indices"}`); none picked = whole sketch.
Thin walls ignore regions. Steps reorder by long-press-dragging a row onto another (`timeline.reorder`) or
Move up/down in the row menu; SolidCraft refuses moves that would break a step and the drawer shows why.
Sketch mirror: in Select, pick the mirror line first (a line or the X/Y axis), then what to copy; the bar's Mirror
button runs `sketch.mirror {line, entities}` (SolidCraft adds the symmetry constraints).
Auto-compaction (`Compaction.swift`, `AgentSession.compact`): before a model call, when the history is past 75% of the model's context window (`ModelInfo.contextLength` from the provider's list; none counts as 200k, and none counts as more than 200k), a model writes up the history and the summary replaces it (a user message marked `_compacted`); the person's message the history ends with is kept after it when short. The size is the last call's own token count plus an estimate of what was added. The summary is written by the provider's compaction model (the gear on its card ▸ Long chats ▸ Compaction model: `compactModel(for:)`, `compactModel.<provider>` in defaults; empty = the chat's own), as a plain call with no tools (never a background request). The transcript gets a "compacted the conversation" tool row that opens to the summary, with its cost; a failed summary leaves the history alone and waits for 8 more messages. Tests: `CompactionTests`.
Dock headers resize too: `dockGrip()` (StudioView.swift; same modifier in Traces) on the chat header with its margin, the drawer's, a feature panel's and the Selected card's makes an up/down drag there do what the dock's top edge and the tools do (`DockGrip` in the environment, set only on the dock); a drag that starts on a header button doesn't run it. It is a UIKit pan that only begins vertically (`VerticalPan`), so a sideways swipe on a header still pages the row.
Bottom dock: the editor and agent (after the Selected panel on small screens) in one horizontal ScrollView (16 pt `dockGap`); on larger screens the two share the width side by side. Panel widths are fixed (no column drag). On small screens (`narrow`) each panel is nearly the full width instead (`dockPeek` of its neighbours showing) and `DockPaging` (same struct in Traces) moves one panel a swipe: the middle one settles centred, the first and last rest against the row's ends; it opens on the editor (`showDock`, which scrolls `dockScroll` to the same offsets). Every panel resize (dock edge, tools) taps a haptic when the drag takes hold and a firmer one at its size limit (`Haptics` in StudioView.swift).
Thumbnails render on a background queue with one kept `SCNRenderer`; the start page redraws via `Thumbnails.updates`.
Costs (`Pricing.swift`, same table as Traces'): model lists show $ in / out per million tokens (Claude list prices by id,
since the Models API has none; OpenRouter's `pricing`). Each model call's usage (`_usage` on the reply) is priced (OpenRouter's
reported `usage.cost` first) and shown under that step's reply, or on its first tool call when it has no text; the panel header
shows the chat's running total (`AgentSession.total`, saved with the chat; recent chats show it too).
Agent screenshots: nurby-core installs SolidCraft's CPU rasterizer as the headless renderer (`install_renderer`), and
`ToolResult.images` carries MCP image content; `AgentSession` shows the picture on the tool row and sends it to the model
as a user turn after the tool results (both providers' chat formats take tool results as text only). Tool rows tap open to their
arguments and result (`Entry.arguments` / `result`, pretty JSON, saved with the chat). Both providers stream (`SSE.events`):
the Claude API asks for `thinking: {type: "adaptive", display: "summarized"}` where the Models API lists adaptive thinking
(`ModelInfo.supportsAdaptiveThinking`) and rebuilds the content blocks (signatures included) from the deltas; OpenRouter shows
`delta.reasoning` when a model sends it (else `delta.reasoning_details` summaries or text); OpenAI models (`openai/…`) only
send a summary when asked, so their requests carry `reasoning: {summary: "auto"}` (`OpenRouter.asksForSummary`). OpenRouter's settings
sheet shows what is left on the saved key (`OpenRouter.balance`: the account's credits less use, else the key's own limit). Each model call's thinking is one `.thinking` entry, `live` while it streams, shown as a
"Thinking…" row with its last four lines that taps open to the whole text. Primitives (box, cylinder, sphere, cone,
torus; `FeatureKind.primitives`) are timeline features like any other: the drawer lists them, tapping opens their panel (sizes as
`dN` inputs, operation, placement point `corner` / `base` / `center` via `timeline.edit`), and "Add shape" in the bar makes a new one
(on the picked face, else the origin) with live preview. While a primitive panel is open, `DesignModel.mover` puts a blue handle at
its placement point in the view. The model leaves the primitive out while its panel is open (a new one isn't run; an edited one is `timeline.suppress`ed in the preview) and the view draws it see-through from the panel's values instead (`Mover.shape` → `ViewportView.ghostNode`, blue, red for a cut; sizes that are a parameter's name use its value); ✓ applies it once. A one-finger drag starting on the shape or handle moves it over the ground (square to the view when
seen from the side) and the see-through shape follows the finger.
Panel inputs use `PanelField` (`.panelField()`: continuous rounded box, semi-transparent black on dark, white on light); the step's
name is one too (no pencil). A field holding an expression shows what it comes to inside it (`ExpressionValue`, `= 62 mm`, from
SolidCraft's `expr.evaluate` via `DesignModel.evaluate`, cached in `evaluations` and cleared when the parameters change); the
primitive ghost uses the same values, so sizes and placements written as expressions draw too.
Keyboard: while one covers the screen (`keyboardWillChangeFrame`, measured against the screen, so a hardware keyboard's bar or a
stale one after rotating doesn't count) a Done strip sits over it (`StudioView.keyboardDone`, `safeAreaInset`, light blur).
Files live where Traces keeps its library: on iPhone/iPad the app's iCloud container `iCloud.com.sammy.nurby` (iCloud Drive ▸ Nurby; `FilesFolder`, which moves what the app's own Documents held into it the first time iCloud answers, and falls back to the app's own Documents with iCloud Drive off or in a build SelfStore re-signed itself, which has no container), ~/Documents/Nurby on the Mac (`DesignModel.filesDir`). The iOS target has `DEVELOPMENT_TEAM` so SelfStore signs it with Xcode; the Mac app has no iCloud entitlement. Not yet checked on a device against iCloud Drive.
The Mac app is the iPad app through Mac Catalyst (`Nurby-Mac` target; the xcframework has a macabi slice).
Pointer hover (Mac, iPad trackpad/Pencil): in a sketch,
the drawing tools show the snap, its guides and the line / rectangle / circle a click would finish (`SketchController.pointer`, `UIHoverGestureRecognizer`).
Snap guides are full-strength orange, 1.5 pt, dashed 4/3.
Intelligram (contract: `../intelligram/docs/APP_INTEGRATION.md`, app id and callback scheme `nurby`): Settings' first provider. "Sign in with
email" runs `ASWebAuthenticationSession` on `{host}/connect`, checks `state` and that `base_url` is on that server, and keeps key/email/base_url
as JSON in the Keychain per server (`aiproxy-live` / `aiproxy-test`); signed in, it shows the email, today's spend / limit (`GET /key`),
Manage account (`AIProxyManageView`: `/manage` in a WKWebView with a Bearer header and a non-persistent data store; status refreshes on
close) and Sign out (deletes the key). Errors: 401 signs out (error row with "Sign in"), 402 / 429 show the message with "Manage account"
(`Entry.action`). Settings › Developer › "Intelligram server: Live / Test" (TEST badge by the provider); Test offers the free `aiproxy/echo`
model (no tools: the agent just shows its reply). Unit tests: `NurbyTests` (Swift Testing, `xcodebuild test -scheme Nurby`).
The sign-in email's "Open Nurby" button opens `nurby://signin?code=123456` (scheme registered in both Info plists): `AIProxy.receiveSignInCode`
(from `ContentView`'s `onOpenURL`) puts the code on the clipboard, to paste into the sign-in sheet that is still open.
Intelligram background requests (`AIProxyJobs.swift`, `AIProxyPush.swift`; contract's "Background requests"): every model call sent through
Intelligram (never the Claude API or the user's own OpenRouter key) carries `X-AIProxy-Background: 1`, `-Title` (design name, else the chat's first
line, percent-encoded) and `-Ref` (the chat id), so the server finishes it without the app. Each step first saves the chat (the history up to
the call), and when the response's headers arrive writes a `PendingStep` (job, chat, server, design, model, history count) to
Application Support/AIProxy/Pending/<chat>.json. Whole reply read: chat saved, step removed, `POST jobs/{id}/ack`. Connection lost once the
job is known: never a second POST; `OpenRouter.reattach` reads `GET jobs/{id}/stream` from the start into a clean `Reply` (the thinking row is
dropped first, `Call.onRestart`), waiting while the app is in the background, six tries in a row before `AIProxy.Detached` (the step stays
pending). Lost before the headers: the chat's newest unseen job is looked up (`jobs?ref=&unseen=1`) and read instead. Stop sends
`DELETE jobs/{id}`. `AgentSession.resumePending` (launch, scene active, a notification; `RootView.resume`) checks `GET jobs/{id}`: done/running
opens the chat and its design, reads the reply and carries on with the tool calls and next steps; failed shows the error row; cancelled / 404
drops it; a chat file with more history than the step's count already has the reply (`Start.saved`: only its tool calls run). Notifications
(iPhone/iPad only; the Mac app is ad hoc signed, so it never registers): `Nurby.entitlements` (`aps-environment`), `Nurby-Info.plist`
(`UIBackgroundModes: remote-notification`, merged with the generated plist), `AppDelegate`; the token goes to `POST devices` at launch, after
sign-in and on a server switch, `DELETE devices/{token}` on sign-out; permission is asked the first time a message is sent with Intelligram. A tap
opens the chat (`aiproxy.ref`) and resumes; in front, no banner for the chat whose turn is running; delivered in the background,
`AgentSession.storeReply` saves the reply into the chat's file (tools are not run there; they run on return). Tests: `AIProxyBackgroundTests`
(a URLProtocol stub, never the real hosts).
Providers (`Provider`, in list order): Nurby AI (Intelligram, at intelligram.org; "Nurby AI" in everything the user reads, with "Powered by Intelligram" under it on the provider card and in its settings; `AIProxy` in code), OpenRouter,
Anthropic, OpenAI (`OpenRouter.complete(openAI: true)` on api.openai.com/v1: `stream_options` for usage, no OpenRouter fields, model list
from `/v1/models` without prices, so its chats show tokens only). Intelligram is always the Live server; Settings has no switch (`-aiproxyTest`
launch argument picks Test). Web search: with Nurby AI and OpenRouter every call offers OpenRouter's server tool
(`OpenRouter.webSearchTool`, Exa, 5 results); `usage.server_tool_use_details.web_search_requests` → `Usage.searches`, priced from
`cost_details` when it is there, else `Usage.searchPrice` each (already inside `usage.cost`, so the chat total has it); the transcript gets
a "web search · 2 searches $0.014" row that opens to the pages (`url_citation` annotations). Chat list: an empty chat and an open one are two
pages that slide (`AgentPanel.chatList` / `transcript`); typing on the list filters it (`Chat.matches`: title and what was said); a deleted
design's chats are deleted (`DesignModel.onDelete`).
Agent panel layout: the pages fill the glass panel; the header (one glass bar: back + "Chat", then cost, new chat, settings) and the
composer each float on their own glass (`safeAreaInset` top and bottom), so the chat scrolls under both to the panel's edges. Traces' panel is the same. The chat list has no welcome text, just the chats (or examples).
DXF and DWG drawings (`crates/nurby-core/src/drawing.rs`, `DrawingModel.swift`, `DrawingView.swift`): a .dxf or .dwg (`DrawingDocument.isDrawing`) is not a design, it opens in its own
viewer to look at and measure (start page "Open drawing", "Import file" on one, a "Drawings" row of the ones opened, and "Open With
Nurby" from Finder / Files through the `com.autodesk.dxf` / `com.autodesk.dwg` document types in both Info.plists → `RootView.onOpenURL`). `read_drawing`
reads a DXF with the `dxf` crate (ixmilia/dxf-rs; ASCII and binary, not SolidCraft's own `sketch.insert_dxf` reader, and never through
the session) and flattens model space to mm (`$INSUNITS`): lines, arcs, circles, points, sampled paths (ellipse, spline, arcs under an
uneven block scale), text; polyline bulges are true arcs, INSERTs are expanded (nested, arrays, mirrored; layer 0 / by-block colour take the
reference's), a DIMENSION draws its block; what isn't drawn (HATCH…) is counted in `Drawing.skipped`. The picked file is copied to
`filesDir/Drawings`; measurements, hidden layers and the unit are saved beside it (`.<file>.measures.json`) as they change.
`DrawingDocument` holds the view (`center`, `ppm`) and tools: Select (tap an entity: length, ⌀/R, angle, area of a closed one; orange),
Distance (two points by taps, or one drag from the first to the second) and Angle (two lines). Distance points snap like the sketcher's
(`DrawingDocument.snap`): the nearest of end, centre, midpoint, crossing (which gives way to the others) > perpendicular from the first point > on curve > level / upright with the first
point; same orange markers, labels, dashed guides and haptic tick. Curves are found through a grid (`DrawingData.Grid`) and drawn as one
`Path` per layer and colour under the view transform. The viewer is always dark (`DrawingCanvas.ground` black, dark glass, a faint 1/10/100 mm grid with the origin axes, measurements in `DrawingCanvas.measure`), whatever the app's appearance. Mouse / trackpad: drag pans (Select, Angle), a trackpad scroll pans, a mouse wheel
and pinch zoom about the pointer, hover shows the snap, Esc cancels. Red crosses (`DrawingDocument.marks`, `DrawingCanvas.markColor`) show where a point catches: with Distance, at most six ends, centres and middles within 70 pt of the pointer, spaced apart (`places(near:reach:)`, which `snap` shares; crossings catch but get no cross, and the joints of a sampled path are not crossings); with Select, the picked entity's ends, centres and middles, and a tap on one starts a distance from it (`measure(from:)`). An open sampled path (spline, ellipse arc) has a middle too, half way along it. Layer rows have eye toggles. A file with no unit shows its numbers as they are.
A DWG (told by its first bytes, `AC10…`, not its name) is decoded by `acadrust` (MPL-2.0, pure Rust, R13 to 2018+; strict first, then its failsafe mode),
written to binary DXF in memory and read by the same dxf-rs path (`load_dwg`), so both formats share the flattening.
Tests: `cargo test -p nurby-core drawing`; `NURBY_DWG_DIR=<folder> cargo test -p nurby-core dwg_folder -- --ignored --nocapture` reads every .dwg in a folder and prints what came out.
Settings: Nurby AI is the provider until another is picked (`AgentSession.provider`), OpenRouter is second in the list. Its account, in its card's settings sheet, uses
`AIProxyPerk` and `AIProxySpendMeter` (SettingsView.swift; the same two views are in Traces' AIProxyViews.swift): signed out,
what it gives and a wide Sign in button; signed in, the email, today's spend as a bar against the daily limit, Manage account and Sign out.
On the Mac, Settings is a window of its own (`SettingsWindow`, a second `WindowGroup` opened with a value so there is only ever one; app menu ▸
Settings…, ⌘,), which needs `UIApplicationSupportsMultipleScenes` in `Nurby-Mac-Info.plist`. iPhone and iPad keep the sheet. `-NurbySettings` opens Settings at launch.
Windows (`Windows.swift`): each main window (`WindowRoot`, `WindowGroup(for: WindowTarget)`) has its own `DesignModel` (SolidCraft session)
and `AgentSession`, and is presented with what it shows (`WindowTarget`: a design or drawing by file name, nil = start page), kept current
by `RootView.shown`. On the Mac File ▸ New Window (⌘N) opens a start page, design and drawing cards have "Open in New Window", and opening
one another window shows (`OpenWindows.shared`) brings that window forward instead and closes the start page it was picked from (two sessions on one file would save over each other;
Rename / Delete are off for those). Agents share settings: a change to the provider, a key, the sign-in or the model posts
`NurbyAgentSettingsChanged` and the other windows' agents reread UserDefaults and the Keychain (`reloadSettings`); the Settings window has an
agent of its own. `resumePending` leaves a step to the window showing its design, and one window at a time per step (`resumingChats`).
`AppDelegate.noAutomaticTabs` turns off `NSWindow.allowsAutomaticWindowTabbing` (through the runtime) so Settings and new windows never
open as tabs (macOS's default tabs new windows in full screen).
Settings' providers are cards down the page (`ProviderStack` in ProviderCards.swift; the same file and `ProviderShaders.metal` are in Traces, keep them in step), each on its own Metal colour effect (`ProviderBackdrop`: aurora for Nurby AI, routes for OpenRouter, clay contours for Anthropic, rings for OpenAI; still with Reduce Motion). The provider the agent runs on has a blue ring; a tap on another card changes it. A card's model button opens `ModelPickerSheet` (searchable, with prices; "Sign in" / "Add a key" opens the settings instead while there is no key) and its gear opens `ProviderSettingsSheet` (the API key, or Nurby AI's account). Signed out, Nurby AI's card has a Sign In button in the gear's place (`ProviderStack.needsSignIn`): it starts the browser sign-in at once (`SettingsView.signIn`, an `ASWebAuthenticationSession` on the shared browser session, so the browser's saved emails and cards fill in), and the account sheet closes itself on sign-out. Keys and models are read and set per provider (`AgentSession.key(for:)` / `setKey`, `model(for:)` / `setModel`, `listModels(for:)`, `chooseDefaultModel(for:)`), so Settings has no per-provider sections. The Mac's Updates section is `UpdateCard` (same file): a plain, still symbol for the state, version, when it last looked, and Check Now / Restart to Update.
Draw mode (`DrawMode.swift`): Draw, first in the operations bar, puts an orange PencilKit pen on the live view (the camera stays still; the bar becomes
`DrawBar`: Cancel, Erase, Undo, Clear, Note, Make it). Make it sends the view with the strokes at once (default text "Make what I drew."); Note, or a tap in the
message box, attaches it to add words first; it also waits there when it can't go (busy, no key or model, a model without vision). With the picture goes
`ViewportHandle.describe`: model coordinates in mm along each stroke (on the part's surface, else on the ground, or on the plane facing the viewer from the side)
and a height for strokes drawn straight up; `AgentSession.drawingContext` tells the agent to build it. Strokes follow the part when the view resizes (`DrawCanvasView.fit`).
Errors (`ErrorCard.swift`): one card everywhere: icon, a plain title, why, and a button when there is something to do; never raw red text. `ErrorText` turns the engine's words
into that (titles by command id, command names and status codes dropped). `DesignModel.error` floats above the tools (`ErrorToast`, also on the start page) until dismissed, something
works or 10 s pass, with "Fix with agent" for modelling commands (`errorCommand`); feature panels, Settings and the chat show the card inline. Chat errors carry an
`Entry.action` (sign in, account, settings, try again = `AgentSession.retry`, continue after the step limit); things to set up are blue, failures red.
Sheet metal (SolidCraft's `sheet.*`; `FeatureKind.sheetMetal`, raw values = its feature types `BaseFlange` / `EdgeFlange` / `Hem`): the bar's "Sheet metal" tool opens a
chooser (`OperationsBar.sheetChooser`): Base flange, Edge flange, Hem, Unfold / Refold (`DesignModel.unfolded`, run directly) and Flat pattern; all but the first need a sheet
(`DesignModel.hasSheetMetal`). `FeaturePanel.sheetForm`: a base flange takes a sketch (whole), "Thicken to the other side" (`flip`) and the sheet's rule values (thickness, bend radius,
K-factor: `DesignModel.sheetRule` from `sheet.rules`, written with `sheet.manage_rules` before the flange, so a changed rule is its own undo step; editing a base flange edits its rule
the same way and every bend rebuilds); an edge flange takes height, angle, where the bend starts (`position`), where the height is measured from (`height_from`), `flip` and edges; a hem
length, `flip` and edges. Edges are held as points like a fillet's (`roundsEdges`); both preview live and show the engine's error in a card. Edits: sizes are `dN` inputs, the rest
`timeline.edit` (`flip`, `position`, `height_from`, `edges`). `FlatPatternPanel` (in the editor, `StudioView.flatPattern`) draws `sheet.flat_pattern` (outline, cut-outs, bend lines blue up /
orange down), lists the blank size, rule and bends, and shares the DXF (`sheet.export_dxf`, also in the design menu) or the bend table CSV from Exports. The agent is told to read
SolidCraft's `solidcraft-sheetmetal` skill before sheet metal work. Not in the touch UI yet (agent only): contour / path flanges, fold, convert, perforate, flange segments, several rules.
Test: `cargo test -p nurby-core sheet_metal`.
Questions: the agent has one tool that isn't SolidCraft's, `ask_user {question, options?}` (`AgentSession.askTool`, added to the tool list). The loop doesn't answer it: it shows
a `.question` entry (`AgentPanel.questionRow`: a card with the options as buttons while it is the one waited on) and ends the turn; the next message (typed, or a tapped option) goes into
the history as that call's tool result instead of a user message (`openQuestions`, `awaitingAnswer`; pictures sent with an answer follow it as a user turn). Test: `aQuestionEndsTheTurnAndTheNextMessageAnswersIt`.
On-device model (`OnDeviceAI.swift`, Apple's FoundationModels; same file in Traces): a design started from the start page's prompt is named from the request (`DesignModel.suggestedName`,
used by the first save instead of "Design"), and a chat gets a title of a few words after its first answered turn (`AgentSession.nameChat`, saved as `named`). Without the model both fall
back to what they were. A new design opens on the chat (`AgentSession.opensOnChat` → `StudioView.openOnChat`; the dock's home panel becomes the agent). The composer's model button has no menu: it opens Settings.
Settings' Nurby AI card is twice the height of the others and lists what it gives (`ProviderCardInfo.points`) as three short bullets: one bill for every model in multiple apps, login with just your email, requests can finish streaming in the background (the user's wording; the same bullets are in Traces, Inky and TinyBot).
Provider cards have no Use button: a tap anywhere on a card (but its buttons) makes it the provider in use; the card in use has a bright blue ring around it, a small gap out (no "In use" badge); the gear is at the top right and the model button at the bottom right.
Nurby AI's model list is public (`{host}/api/v1/models` without a key), so it loads and its picker opens before sign-in (the card's button says the model, or "See models"); a model picked while signed out leads on to the sign-in sheet.
Not yet: arcs in the touch sketcher,
voice input, a Metal/wgpu viewport, the 60 fps / 50-feature gate on an iPad.
Intelligram's recommended models (contract's "Recommended models"; set on the server's /admin/models): `GET {base_url}/apps/nurby/models` is read whenever Intelligram's model list loads and kept per server. The first recommended model the server lists is the default, and the model follows it until the user picks one themselves (`AgentSession.modelToUse`, `pickModel`, `modelPicked.aiProxy` in defaults); with none recommended the app picks as before. Recommended models come first in the model list.
Intelligram account, drawn by the app (contract's "The key's device" and "Native account screen"; `AIProxyAccount.swift`, `AIProxyAccountView.swift`): Manage account (Settings and the chat's 402 / 429 card) opens `AIProxyAccountView`, read from `GET /account` and `GET /account/charges` by `AIProxyAccountModel`: email and billing status (active, no card, payment failed, free), the card with Manage card (the only thing still on the web: `AIProxyManageView`), today's spend and the daily limit (a field, `PATCH /account {"limit"}`; a 400 shows the server's message), unbilled and 30-day usage by app, billing history (rows open to period, requests, usage and fees; "Show older charges" pages with `before`), connected apps with their device ("This device" on this key) and the server's `terms` as footnotes. 401 signs out. A server from before these answers 404 (`AIProxy.Unavailable`): the sheet is the web dashboard, as it was. The key's device (`AIProxy.Device.current`: name, hardware model, `ios` / `ipados` / `macos`, system) goes to `POST key/device` after sign-in and whenever a status refresh (`refreshProxyStatus`, now also at launch) shows none or another (`AgentSession.reportDevice`); silent on failure, once per launch on a 404. Tests: `AIProxyAccountTests`.
- Chat while the agent works: a message sent during a turn is queued (`AgentSession.queued`, shown faint as "Queued"; the cross takes it back) and handed to the model after the step's tool results, or when the turn would have ended, so the turn carries on with it. After a turn that was stopped or failed the queue waits (its first row has Send). Several chats can run at once in a window: the panel's back and new-chat buttons (`anotherChat`, `show(_:)`) give a running chat's place on screen to another `AgentSession` of the same `Group` (`WindowRoot.Models.agent` is the one on screen), and the list shows a spinner on chats still running. `newChat()` and `open(_:)` themselves still stop the turn; opening another design stops every chat (`leaveDesign`). Chats running side by side work on the same design. Tests: `AgentChatsTests`.
- iCloud on the start page (`CloudSync.swift`; the same file is in Traces, keep the two in step): a design's or drawing's card has a `CloudBadge` while iCloud Drive isn't done with it: a cloud while the file is only in iCloud, a spinner beside the cloud while it comes down, a cloud with an up arrow until this device's copy is in iCloud. `CloudSync.watch` (while the start page shows; every second while something is missing, else every four) reads the files' own iCloud resource values in Designs and Drawings and asks iCloud for every missing file, so they come down by themselves; a tap on one that isn't here opens it once it is (`StartView.here`). A file that is only a `.name.icloud` stand-in is listed under its own name (`CloudSync.real` in `savedDesigns` / `DrawingDocument.saved`). Not yet checked on a device against iCloud Drive (the tracker is, on the Mac, in Traces).
