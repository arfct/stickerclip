# Stickerclip assessment: origin/main e7a2b8e

Assessed 2026-12-09 on Magritte, Xcode 27.2.0, own simulator (iPhone 17-class, iOS 27.2, since deleted). No repo code was changed. Evidence labels: **[test]** = a probe test I wrote and ran against StickerKit/LibraryModel in a throwaway worktree, **[ui]** = XCUITest-driven run of the real Messages extension in the simulator, **[log]** = the app's own `diagnostics.log` or the system log, **[screenshot]**, **[code]** = reading of the code only, not observed running.

Evidence directory: `` (`probe-run*.log`, `ui/*.png`, `ui/*.txt`, `ui/run*.log`, `diagnostics.log`, `test.log`, `build-signed.log`).

## 1. Verdict

Not ready to ship, and not working well as it stands. Only the Messages extension is real: the app and the Share extension are still P0 placeholders, and iCloud sync and the old-library migrator do not exist. The one implemented flow (add from Photos, edit, save on exit) loses the sticker in two ordinary situations that I reproduced: tapping Bigger or Smaller on a default bordered photo, and pressing Home with the editor open. StickerKit itself is tidy, builds clean under Swift 6, and its 40 tests pass, but those tests miss every bug below.

## 2. Findings

### P0: crash / data loss

**P0-1. Bigger/Smaller deletes the draft's file; the sticker is silently lost on exit.**

Status: Fixed in this PR: every re-render gets a new file name (render counter), so a same-size redraft never deletes its own file. Tests `redraftToTheSameSizeKeepsItsFileAndCommits`, `biggerAndSmallerOnASteppedDownPhotoNeverLoseIt`.

- Where: `StickerKit/Sources/StickerKit/DraftSticker.swift:42` (name is `<id>-<size>-<border>.<ext>`), `:52-56` (`redraft` writes the new file, then deletes the old draft's file), triggered by the size ladder in `StickerRenderer.swift:81-88`.
- What fails: when the re-render lands on the same actual size, the new file has the same path as the old one, so `discardFile(of: draft)` deletes the file just written. The draft now points at nothing; `commit` (`DraftSticker.swift:61`) throws and the sticker never reaches the library.
- How common: a bordered photo is always PNG (`StickerRenderer.swift:107`) and does not fit 500 KB at 516 or 408. **[test]** `PROBE L size=516 bordered png bytes=860063 fits=false`, `size=408 ... bytes=546448 fits=false`. So with default options (408, border on) a photo renders at 300, and the first tap of either Bigger (516 → 300) or Smaller (300 → 300) hits the collision.
- Evidence:
  - **[test]** `PROBE A bigger: requested=516 size=300 ... sameURL=true fileExists=false`; `PROBE A commit threw: ... Code=260 "The file ...-300-true.png couldn't be opened because there is no such file."`; `PROBE A library count=0`. Same for Smaller: `PROBE A2 first.size=300 smaller.size=300 sameURL=true fileExists=false` (`probe-run1.log`, `probe-run4.log`).
  - **[ui]** runH: Photos → Add → Bigger ×2 → tap the message field. Library unchanged afterwards. **[log]** `5:21:00 PM [StickerclipMessages] import failed: NSError ... Code=260 "The file "C7E5C11D-...-300-true.png" couldn't be opened because there is no such file."`
  - **[screenshot]** `ui/h2-bigger-twice.png`: the preview still shows the sticker after the file is gone (`MessagesStickerView.swift:22` skips the update because the URL is unchanged), so nothing warns the user. No alert appeared on exit or on reopening (`alerts=0` in runH, runI).
- Fix: give every render a unique filename (append a fresh UUID or counter), or skip the delete when `updated.url == draft.url`. Add a StickerKit test for "redraft that resolves to the same size keeps its file".

**P0-2. Pressing Home (backgrounding Messages) with the editor open loses the sticker.**

Status: Fixed in this PR: `willResignActive` finalizes the draft synchronously into the library before returning; drafts live in the App Group and orphans (including old `tmp/Drafts`) are adopted on next launch. Tests `finalizeWritesTheStickerBeforeReturning`, `orphanedDraftsAreAdoptedIntoTheLibrary`. Pressing Home on a device was not exercised.

- Where: `Messages/MessagesViewController.swift:48-50` (`didResignActive` starts an unstructured `Task` to commit), `DraftSticker.swift:30-32` (drafts live in the extension's `tmp/Drafts`), `Shared/LibraryModel.swift:20` (draft is memory-only, nothing restores it on launch).
- What fails: the commit does not happen before the extension process goes away, and the next launch has no knowledge of the orphaned draft file.
- Evidence: **[ui]** reproduced three times (runD2, runE, runI): Photos → Add → editor up → Home → reopen Messages. Each time `editor=false`, no new library file, and the draft file was left behind in `tmp/Drafts` (`EA5C1885…-300-true.png`, `ABC1556E…-300-true.png`, `959E0E3C…-408-true.png`; see `final-container-state.txt`). **[log]** in runI the extension exited about a second after Home: `FBProcessExit ... "The process exited with signal 9"` at 17:22:05, with no commit line in `diagnostics.log`. Control: leaving the editor by tapping the message field did commit (runF, library file `2026-12-10T01-18-28Z-8311e094-border-300.png`).
- Not established: whether `didResignActive` was called at all before the kill, and whether a physical device kills the extension as promptly as the simulator did. The outcome (sticker gone) is observed; the exact mechanism is inferred.
- Fix: do not rely on exit to save. Write the sticker into the library when it is created and make the editor modify/replace it (Discard deletes it); or at minimum commit synchronously in `willResignActive` inside `ProcessInfo.performExpiringActivity`, and adopt leftover `tmp/Drafts` files on `load()`.

**P0-3. The migrator from the old app does not exist; upgrading users would see an empty library.**

Status: Fixed in this PR: `LegacyMigrator` imports from the extension's `Documents` and from the ubiquity container's `Documents` (1.x builds 1a678c2 to 5339999), decodes each copy before removing the original, content-hash names make it idempotent and resumable. Tests in `LegacyMigratorTests` and `LibraryBootstrapTests`.

- Where: nothing in the tree. `git grep -i migrat e7a2b8e` over Swift/plist/yml matches only a comment at `StickerStore.swift:61-63` ("before the migrator has renamed it"). Design: `docs/plans/2026-09-19-rebuild.md:137-143` and the `Migrator:` test line at `:257`.
- What fails: **[code]** the old app (1.1.1, `d727147`) keeps stickers in the Messages extension's own `Documents`. The new code only reads `<App Group>/Library/Application Support/Stickers` (`LibraryLocation.swift:55-56`). Shipped as an update, existing stickers stay on disk but are never shown. Not observed: I had no old-app container to upgrade from.
- Risks for the migrator when it is written, all **[code]**:
  1. The plan says the old iCloud container "was never populated (sync was disabled in code)" (`rebuild.md:57-59`). Git history disagrees for a window: commits `1a678c2` (2022-09-25) through `5339999` *moved* local files into the ubiquity container's `Documents` (`migrateOldFiles`, `moveItem` then `removeItem`) whenever an iCloud account was present; `bc2f63a` (2022-10-14) turned that off. If any build from that window reached users, their stickers are in iCloud `Documents`, not the extension's local `Documents`, and a migrator that reads only the local folder misses them. Whether such a build shipped needs checking against App Store Connect history.
  2. "Verify each decodes, then remove the originals" must be a real image decode. The store's own listing accepts any file with an image extension: **[test]** probe H listed a 0-byte `photo-border-1234.png` and a garbage-bytes `…-border-408.png` as stickers. A size or extension check would let a truncated copy through and then delete the original.
  3. The plan's own warning (`rebuild.md:61-67`): if the extension's bundle ID changes, iOS deletes the old container on upgrade. `project.yml:108` builds the ID from `$(MESSAGES_EXTENSION_SUFFIX)`; my build produced `com.blacktree.stickerclip.MessagesExtension`, which is correct, but that setting is the single thing standing between an upgrade and total loss, and deserves a build-time assertion.
- Fix: implement P5's migrator before any release build; copy (never move), decode-verify, and leave originals in place for at least one version.

### P1: broken or missing feature

**P1-1. The app is a placeholder.** `App/StickerclipApp.swift:8` shows only `StorageStatusView` (`Shared/StorageStatusView.swift:4`, "P0 placeholder"). **[screenshot]** `01-app-launch.png`: a list with "Storage: App Group", "Synced: This device" and a filesystem path. No library, add, edit or delete (plan P3, `rebuild.md:180-188`). `Shared/StickerThumbnail.swift` exists but nothing in the app uses a grid.

Status: Fixed in this PR: the app is the library (grid, paste, Photos, Files, drop, select and delete, storage mode).

**P1-2. The Share extension saves nothing.** `Share/ShareViewController.swift:18-29` shows the same status view and a Done button; the shared items are never read. `Share/Info.plist:27-32` activates it for up to 20 images or one web URL, so "Save to Stickerclip" appears in share sheets and does nothing. **[code]**; I did not drive a share sheet.

Status: Fixed in this PR: the Share extension saves images, links and text through `StickerImporter` and reports the result.

**P1-3. No iCloud sync.** `LibraryLocation.swift:42` defaults `preferringCloud` to false and no caller passes true; there is no `NSMetadataQuery`, `NSFileCoordinator`, placeholder handling or local→cloud move anywhere. **[screenshot]** `01-app-launch.png` shows "This device". The task brief's "mirrored to iCloud Drive" describes the plan, not the code. The iCloud entitlements and `NSUbiquitousContainers` are declared, so the container would appear in Files, empty.

Status: Fixed in this PR: `Documents/Stickers` in the ubiquity container when an account is available, coordinated reads and writes, `NSMetadataQuery` changes as an `AsyncStream`, placeholders and download requests, one-time move of local stickers, account-change handling. Tested against a fake container; not verified with a real iCloud account.

**P1-4. Two adds that overlap drop one sticker.** `Shared/LibraryModel.swift:73-88`: each `add` commits the existing draft *before* its own render; if a second add starts while the first is still rendering (double tap on Paste, or a paste while a pasted URL is still downloading), both see no draft, and the later assignment at `:84` overwrites the earlier draft without committing it. **[test]** `PROBE C saved=1 of 2`. Fix: serialise adds (a queue or an `isImporting` guard that awaits), or commit whatever `draft` holds immediately before assigning the new one.

Status: Fixed in this PR: `DraftSession` serializes adds and commits. Tests `overlappingAddsKeepEverySticker`, `overlappingEditsAndAddsKeepEverySticker`.

**P1-5. Built version is 1.0 (1), below the shipping 1.1.1.** `project.yml:15` sets `MARKETING_VERSION: "2.0"`, but the built bundles report `v1.0 (1)` for all three targets (**[observed]** via `plutil` on the built `.app`/`.appex`; the committed `*/Info.plist` files hard-code `1.0`). App Store Connect rejects an update whose version is not higher than the live one. Fix: use `$(MARKETING_VERSION)` / `$(CURRENT_PROJECT_VERSION)` in the `info.properties` blocks.

Status: Fixed in this PR: Info.plist values follow `$(MARKETING_VERSION)` and `$(CURRENT_PROJECT_VERSION)`; all three bundles build as 2.0 (20).

### P2: wrong behaviour / UX

**P2-1. Bigger does nothing for bordered photos, and the buttons track the requested size, not the real one.** `Shared/StickerEditorView.swift:28-30` indexes on `draft.options.size`; the renderer silently steps down (`StickerRenderer.swift:81-88`). A photo with the outline on can never exceed 300 (**[test]** probe L above), yet Bigger stays enabled and each tap changes only the remembered preference. Fix: base the controls on `draft.size`, disable steps that cannot be honoured, and consider a smaller encoding for bordered photos so 408 is reachable.

Status: Fixed in this PR: controls follow the rendered size and disable steps that cannot be honoured. Tests `sizeStepsFollowTheRenderedSize` and the renderer's size test.

**P2-2. Animated images are flattened more often than the plan allows.** Plan: "Animated GIF and APNG pass through unchanged when already within limits" (`rebuild.md:173-174`).

Status: Fixed in this PR: large GIFs are scaled frame by frame and APNGs stay animated with the outline on (the outline is not drawn on animations). Tests `largeGIFIsScaledAndStaysAnimated`, `apngWithBorderRequestedStaysAnimated`.

- An animated GIF larger than the chosen edge is reduced to one PNG frame (`StickerRenderer.swift:38-42`). **[test]** `PROBE E source gif ... frames=4` → `out format=png frames=1`.
- An APNG is flattened whenever the outline is on, which is the default (`:46`). **[test]** `PROBE F apng frames in=4 border=true out ... frames=1`; with border off it survives (`frames=4`).

**P2-3. Pasting something unusable gives no feedback.** `StickerImporter.swift:81-94` returns nil for an unusable provider and `LibraryModel.swift:74` returns on an empty list; `ImportError.nothingUsable` is never thrown, so its message (`LibraryModel.swift:162`) is unreachable. **[test]** `PROBE K sources=[]`, `lastError=nil`. Likewise Photos items that fail to load are dropped silently (`AddStickerButtons.swift:124`).

Status: Fixed in this PR: an unusable paste throws `nothingUsable` and is shown; Photos items that fail to load are reported. Importer test for the unusable paste.

**P2-4. Errors raised while leaving are never shown.** The alert lives in the view being dismissed (`MessagesRootView.swift:23`). **[ui]** after the failed commit in runH there was no alert on exit and none on reopening (`alerts=0`). Any save failure at exit is invisible to the user.

Status: Fixed in this PR: a failure while leaving is kept in the App Group defaults and shown the next time any surface opens.

**P2-5. Undecodable files are listed as stickers and show as blank cells.** `StickerStore.swift:64-79` trusts the filename/extension. **[test]** probe H: a 0-byte PNG and a garbage PNG were both returned in `stickers`; only the `.heic` went to `skipped`. `MessagesStickerView.swift:25` then leaves the cell empty. This contradicts the plan's "a corrupt file is skipped and reported" (`rebuild.md:255`), and `skipped` is never shown anywhere (`LibraryModel.swift:12` is its only consumer).

Status: Fixed in this PR: files that do not decode (including truncated ones) go to `skipped`, which the status line shows. Store tests for 0-byte, garbage and truncated files.

**P2-6. Extreme aspect ratios produce an empty sticker file.** `StickerRenderer.swift:115-117` rounds the short edge to 0 and `:108` falls back to `Data()`. **[test]** `PROBE J border=false bytes=0 decoded=nil` for a 3000×1 image. The result is treated as fitting the byte limit and would be saved. Fix: clamp each edge to ≥ 1 px and throw when encoding returns nil.

Status: Fixed in this PR: edges are clamped to at least 1 px and an encoding failure throws. Renderer test for a 3000x1 banner.

**P2-7. A pasted link is downloaded again on every edit.** `DraftSticker.swift:53` re-renders from the source, and a `.remote` source refetches (`StickerImporter.swift:48-49`). **[test]** `PROBE G fetches=3 for 1 paste + 2 edits`. Slow on cellular, and an edit made offline fails. Fix: resolve the bytes once and keep `.image(data)` as the draft's source.

Status: Fixed in this PR: a remote source is fetched once and the draft keeps the bytes. Importer test counts fetches.

**P2-8. No privacy manifest.** **[observed]** no `.xcprivacy` in the built app or extensions; the code uses `UserDefaults` (`LibraryModel.swift:145`) and file timestamps (`StickerStore.swift:24`), both required-reason APIs. App Store submission will flag this.

Status: Fixed in this PR: `PrivacyInfo.xcprivacy` in the app and both extensions (UserDefaults CA92.1 and 1C8F.1, file timestamp C617.1).

**P2-9. Messages extension diverges from the planned surfaces.** Plan: compact shows a paste row and recents, expanded shows the full grid with select and delete (`rebuild.md:193-194`). Code: one compact grid, delete only through a context menu with no confirmation or undo (`MessagesRootView.swift:71-75`); `didTransition` is relayed but nothing changes with it. **[code]** for the delete path, which I did not exercise.

Status: Fixed in this PR, with a product call: compact shows the stickers with Paste and the add menu floating in the bottom-right corner over the scrolling grid, expanded adds storage status and Select with a delete confirmation. Compact shows the whole scrollable grid rather than a separate recents strip; the plan is updated to match.

### P3: polish

- **Orphaned drafts accumulate.** Nothing clears `tmp/Drafts`; three files were left after my runs (**[observed]**, `final-container-state.txt`).
  Status: Fixed in this PR: adopted into the library on next launch, see P0-2.
- **Wrong alert title for delete failures.** `LibraryModel.swift:131` routes a failed delete into `lastError`, shown under "Couldn't make a sticker" (`MessagesRootView.swift:23`). **[code]**
  Status: Fixed in this PR: notices carry their own title ("Couldn't delete a sticker").
- **Any pasted text becomes a sticker, at any length.** **[test]** 3000 characters render as an 80×408 sliver (`probe-text-3000.png`). Text is drawn black (`StickerRenderer.swift:63`), so with the outline off it is unreadable on a dark transcript. **[code]** for the dark-mode point.
  Status: Fixed in this PR: text is limited to 120 characters with a clear message, and drawn dark with a white edge so it reads on dark transcripts.
- **`diagnostics.log` grows without bound** and gains a line on every launch of every process (`Diagnostics.swift:23-35`, `LibraryLocation.swift:58`). **[code]** plus the log itself.
  Status: Fixed in this PR: the log is trimmed past its limit. Test `logIsTrimmedPastItsLimit`.
- **Bottom bar covers the top of the first grid row while the editor is open.** **[screenshot]** `ui/h2-bigger-twice.png`. Intentional per the comment at `MessagesRootView.swift:79`, but it reads as overlap.
  Status: Fixed in this PR: the editor is part of the scroll content, and the floating controls sit in the bottom-right corner with a bottom margin on the grid that lets every row scroll clear of them.
- **Two `result of 'try?' is unused` warnings** in the build (`build-signed.log`); no Swift 6 concurrency warnings.
  Status: Fixed in this PR: the simulator build has no Swift warnings.
- **Size constants disagree with their comment.** `Sticker.swift:25` says the envelope is 300-618, while `StickerSize.all` offers 192, 144 and 96.
  Status: Fixed in this PR: the comment describes the sizes offered.

## 3. What I verified, and how

- **Build:** all three targets build for the simulator from a detached worktree at e7a2b8e with a generated project (`** BUILD SUCCEEDED **`, 5 warnings, none about concurrency). Bundle IDs in the product match the plan.
- **Unit tests:** StickerKit's suite passes on the simulator: `Test run with 40 tests in 6 suites passed` (`test.log`).
- **Probe tests:** 13 extra Swift Testing cases of my own (A, A2, B-L) run against StickerKit and `LibraryModel`; results quoted above, full output in `probe-run1.log` … `probe-run4.log`. They lived only in my worktree, which is removed.
- **App launch:** installed and launched; screenshot `01-app-launch.png`. The App Group container resolved in the simulator ("Storage: App Group").
- **Messages extension, end to end by XCUITest:** opened the extension in Messages; empty state; Photos picker → Add → editor; Smaller; Bigger; leave by message field (saves); leave by Home (loses); reopen; grid with saved stickers. Screenshots and accessibility dumps in `ui/`.
- **Memory:** a 48 MP JPEG (8064×6048) renders with a peak footprint of 31 MB (`PROBE I2`), so large photos are not a jetsam risk in the renderer.
- **Crashes:** no Stickerclip crash reports in `~/Library/Logs/DiagnosticReports` during the session.
- **Old app's storage behaviour:** read from git history (`d727147`, `1a678c2`, `bc2f63a`, `5339999`).
- **Cleanup:** simulator shut down and deleted; my worktree removed; main checkout has no changes (`git status --short` empty); `.worktrees/device-build` untouched.

## 4. What I could not verify, and why

- **The Paste button and ⌘V.** A synthetic tap on the paste control and a synthetic ⌘V both produced no editor (runA, runB; `ui/a1-after-paste.png` shows the extension expanded and still empty). `UIPasteControl` is designed to ignore non-user touches, so this says nothing either way about real paste. Paste, the app's headline feature, is untested here and needs a hand on a device. The item-provider reduction behind it was exercised only through probe tests.
- **Peel-and-drag and tap-to-insert of stickers into a conversation.** Not driven.
- **Files import, context-menu delete, the Share extension in a real share sheet.** Not driven; findings on them are code readings.
- **iCloud anything.** No signed-in iCloud account on the simulator, and the code path is disabled. The plan's "POSIX 11 on ubiquity containers" claim is untested by me.
- **Upgrade from the shipping 1.1.1 build.** No old build or old container was available, so P0-3 is a code/history reading. Whether builds with iCloud moving enabled ever shipped is unknown from the repo.
- **Real-device behaviour:** provisioning and entitlements under the real team, extension memory limits, how quickly iOS kills the extension after Home (P0-2's timing), and the device scripts, which I was told not to run.
- **iPad, dark mode, Dynamic Type, VoiceOver.** Not exercised.
