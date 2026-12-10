# Apple Music and Qobuz on neurolambda

The one-way import is complete. Qobuz readback verified 25 private playlists and 641 favorites. The [30-minute read-only preview](#30-minute-two-way-sync) is running. The next milestone is the [Apple Music → Qobuz additions pilot](#30-minute-sync-for-verified-additions). The feasibility research is in [research.md](research.md).

## Pilot scope

- Read a short Apple Music playlist and a few selected saved albums, favorite songs, or favorite artists. Replay can provide a separate playlist when Apple exposes it. The app does not write to Apple Music.
- Match against the signed-in Qobuz account's catalog. Prefer UPC and ISRC when supported by the returned metadata and compare titles, artists, durations, and editions. Hold ambiguous or unavailable items for review. Only convert explicit favorite or follow selections into those Qobuz collections.
- Create a private Qobuz playlist and preserve the order of the selected tracks. Keep selected playlist occurrences separate from favorites. The pilot adds data only and allows up to 20 actions including playlist creation and entries. It skips existing matches and preserves Qobuz-only items.
- The imported music gives the user a way to start listening in Qobuz. Past plays, counts, and recommendation profiles are outside this import. Qobuz's own recommendations can change as the user follows artists and listens there. [Qobuz Discover](https://www.qobuz.com/gb-en/magazine/story/2025/09/15/qobuzs-new-discover-page-between-human-curation-and-personalised-recommendations/)

## Pilot setup and execution

1. Build the local app and verify Qobuz on neurolambda using the read-only sign-in test below. This step can run during Apple Developer Program activation with the Swift command-line build and an ad hoc signature.
2. After activation, build with full Xcode, an Apple development team, and a matching app ID with MusicKit enabled. Verify consent and read the selected items from the intended Apple Music account. Use the verified Qobuz connection for the bounded preview. The optional Soundiiz metadata handoff is an external transfer and still needs verification in Qobuz. [MusicKit setup](https://developer.apple.com/documentation/musickit/using-automatic-token-generation-for-apple-music-api), [Qobuz transfer guide](https://help.qobuz.com/en/articles/58315-how-to-transfer-your-music-library-for-free-with-soundiiz)
3. Review the bounded preview before applying. Keep the approved items and destination identity in SQLite. Save the pending state before each write. Use a private, distinct playlist with a stable import identifier. Check the destination before retrying after an interruption. If the account changes, a read is incomplete, or a previous write cannot be reconciled, hold the affected operation for review.
4. Verify the resulting Qobuz favorites and playlist in the account. Repeat the same preview and check for duplicate writes. Export the report. The live pilot is the next execution boundary; leave bulk import and scheduled or bidirectional sync to later decisions.

## Qobuz sign-in

1. Use the Qobuz row's existing **Connect…** and **Reconnect…** labels in Accounts, matching Apple Music. Show the Qobuz country field prefilled from the Mac's locale and allow correction. The connection flow starts one visible Playwright browser session with a fresh profile and opens the Qobuz web player. The user completes sign-in on Qobuz's site. Keep the Qobuz-issued authorization-key and manual session options available in advanced setup.
2. Scope the helper to the tab it opens and to HTTPS requests to the Qobuz API. Accept `X-App-Id` and `X-User-Auth-Token` together from the same authenticated request. Also accept the token from the web player's successful Qobuz authorization response when its request supplies the App ID and the response identifies the user. Transfer the pair to the app through a private process pipe. Limit the payload to those values and keep the sign-in data in memory until verification. Use a pinned Playwright dependency and an explicitly configured local runtime so launching from Finder works without shell setup. This fallback depends on the web player's behavior and needs a live check. [Qobuz MCP login](https://github.com/cheubes/qobuz-mcp#login), [Sign-in research](research.md#qobuz-sign-in-for-the-apple-music-import-pilot)
3. Use the existing Qobuz client to verify the account and read album favorites before saving the connection. Reject a returned country that differs from the selected country, and show when the account response does not provide a country to verify. Keep any existing Keychain session and active connection until the candidate passes verification and saves successfully. Reuse the current verification sequence.

   ```swift
   let client = QobuzClient(credentials: credentials)
   let scope = try await client.scope()
   _ = try await client.savedIDs(kind: .album)
   try QobuzKeychain.save(credentials)
   ```

4. On completion, activate the app through its registered deep link and show Accounts. The URL carries a short-lived, single-use completion nonce. Bind it to the active sign-in and accept it only after the app has verified and saved the session. Use distinct URL schemes for the local and signed builds so the correct app receives the callback. A canceled or timed-out sign-in closes the helper and clears its pending nonce. Keep the current app window available if macOS cannot open the completion link. Redact session values from URLs, logs, and reports.

### Read-only test on neurolambda

1. Test the helper handoff with synthetic values. Verify that only the two headers from the allowed request reach the app, that the completion link has no session values, and that mismatched, expired, or replayed links leave the sign-in state intact. Check cancellation and timeout with an existing test connection.
2. Build and launch the ad hoc signed app on neurolambda. Click **Connect…** on the Qobuz row, sign in to the intended account, and confirm the app returns to Accounts without asking for copied headers or a browser key.
3. Confirm account identity, country when available, a catalog search for a known album, and an album-favorites read. An empty favorites list is a valid result. Quit and reopen the same build to confirm the Keychain session restores and a read still succeeds. Record pass or fail without session values. Other than the local Keychain update, this check only reads Qobuz data. Keep the bounded import and any playlist or favorite changes for the later pilot.

## Files

| Path | Responsibility |
| --- | --- |
| MusicImport/App | Account setup, Apple Music source selection, match preview, pilot approval, and results |
| MusicImport/App/MusicImportApp.swift, MusicImport/Info.plist | Register and route the completion deep link |
| MusicImport/Services/AppleMusicClient.swift | Read-only MusicKit authorization and source selection |
| MusicImport/Services/QobuzClient.swift, QobuzSignIn.swift | Qobuz search, account reads, selected writes, browser sign-in, and session storage |
| scripts/qobuz-login/, scripts/build-local-app.sh, MusicImport.xcodeproj/project.pbxproj | Browser helper and dependency lock, local bundle setup, and signed build resources |
| README.md | Local helper setup and read-only sign-in test on neurolambda |
| MusicImport/Services/SoundiizExport.swift | Optional metadata file handoff |
| MusicImport/Import, MusicImport/Storage | Matching, immutable pilot, write recovery, and SQLite checkpoints |
| MusicImportTests/PilotTests.swift | Simulated Apple Music selections and Qobuz pilot checks |

## Checklist

- [x] Narrow the UI, source inventory, and write path to Apple Music → Qobuz. The current pilot uses new local storage keys so earlier mixed import state cannot be resumed through this flow.
- [x] Adapt the fixture pilot for Apple Music selections and a single Qobuz destination. Check ordered playlists, saved items, match ambiguity, repeat imports, account changes, and recovery after interrupted writes.
- [x] Wire the Qobuz row's **Connect…** and **Reconnect…** buttons to the dedicated browser sign-in flow. Synthetic fixtures passed for header selection and cancellation cleanup.
- [x] Add separate completion links for the local and signed builds. Both the ad hoc local build and the unsigned Xcode build packaged the helper and registered distinct schemes. Fixtures passed for mismatched, expired, and replayed links. Live callback delivery is part of the read-only test.
- [x] Run and record the read-only Qobuz test and Keychain restore on neurolambda. The rebuilt signed app returned to Accounts after browser sign-in, verified the DE account, found Miles Davis’s Kind of Blue, and read six album favorites. The same read check passed after restarting and restoring the session from Keychain.
- [x] Configure the Xcode app target with the registered MusicKit bundle ID `dev.kalambet.apps.musicimports` and team `6TAUQFD29R`.
- [x] Verify a signed MusicKit build and connect Apple Music on neurolambda. The signed build passed strict signature verification for `dev.kalambet.apps.musicimports` and team `6TAUQFD29R`. Apple's first developer-token request returned `40402`; a fresh launch connected to the DE storefront and completed the initial library album and playlist reads.
- [x] Preview five tracks from HiFi Gear Audition A in the signed build. Apple Music’s bounded playlist read returned all five tracks. Qobuz returned candidates for all five. The app marked each row for review and selected zero tracks.
- [x] Review the five Qobuz editions and stage the draft. The review sheet shows six destination actions for `Pilot · HiFi Gear Audition A · 7987f5cdceaa`: one private playlist and its five entries in source order.
- [x] Apply and verify the approved live pilot on neurolambda. Qobuz created private playlist `75138900`. The first creation readback was incomplete, so the app reconciled the existing playlist before appending. The importer verified the exact track ID sequence. The Qobuz desktop app independently showed a private playlist with five tracks in source order: Down By The Riverside, Jupiter, Chasse-neige, Main Theme (From "The Magnificent Seven"), and Powerhouse.

## Full read-only Apple Music → Qobuz preview

Add **Full Import Preview** to the signed macOS app and run it on neurolambda. Read the Apple Music library and the connected Qobuz account, display a reviewable proposal, and support a local CSV export. The preview has no apply action and cannot create an import batch. Implementing or running the full import requires separate approval. The existing five-track pilot remains a distinct result. [Reviewed research](research.md#full-apple-music-to-qobuz-preview)

### Capture the Apple Music library

- Enumerate every page of the authorized library playlist list, including readable catalog-backed and noneditable playlists. Follow the tracks relationship's `next` links to the end of each playlist. Record the library ID, name, any available folder path, and the original position of each track. Preserve repeated occurrences and include confirmed empty playlists in the inventory. List unreadable playlists and unsupported entries explicitly. The current picker showed 26 choices, which is a live comparison point for the inventory check. [Library playlists](https://developer.apple.com/documentation/applemusicapi/get-all-library-playlists), [Fetching resources by page](https://developer.apple.com/documentation/applemusicapi/fetching-resources-by-page)
- Enumerate saved albums and explicit favorite songs, albums, and artists through all available pages. Reconcile readable Favorite Songs playlist entries with the flagged-song list using catalog identity where available. Record a missing favorite flag as unknown. Report any gaps in favorite coverage alongside the affected category. Include favorited playlists through the playlist inventory and show their favorite status when available. [Apple Music favorites](https://support.apple.com/en-ca/111118), [Library albums](https://developer.apple.com/documentation/applemusicapi/get-all-library-albums)
- Capture a source snapshot before matching. Keep source IDs and ordered positions even when a cloud upload, video, or incomplete record cannot be matched. Detect repeated cursors, authorization failures, and interrupted reads. Show the observed count and the expected count when supplied. Incomplete categories and playlists stay visibly incomplete. On restart, revalidate the Apple Music account and source snapshot before reusing completed work.

### Compare with Qobuz

- Read owned playlists and current track, album, and artist favorites for the verified Qobuz account and storefront. Cache successful catalog lookups per recording or release identity and storefront within the run. Prefer ISRC and UPC where available, and reuse the strict matching rules for automatic proposals. Show version, artist, release, and duration for ambiguous items. Offer candidate selection in the preview so the user can resolve an edition without modifying either service.
- Compare a same-title Qobuz playlist's full ordered track IDs before reporting it as already present. Flag a title collision or unverified destination read for review. Show new playlists as private proposals with entries in source order. The five-track pilot does not cover the rest of **HiFi Gear Audition A**.
- Propose a Qobuz track favorite or artist favorite only for an explicit Apple Music favorite. Map saved albums and explicitly favorited albums to Qobuz album favorites. Show both reasons when the same album qualifies, and count the destination change once. A track's presence in a playlist proposes a playlist entry.
- Use sequential catalog lookups for the initial live check. The full inventory needed more than 8,000 unique searches, so the subsequent run uses batches of up to four reads and pauses new requests on HTTP 429. Checkpoint source pages and finished matches locally. Recheck account, storefront, and source identity before resuming; restart any source capture that can no longer be validated. Track deferred requests separately from a successful search that found no match.

Keep the preview service limited to Qobuz reads by having the existing write-capable destination protocol extend the read interface. The full-preview entry point accepts only the read interface and produces preview data.

```swift
protocol QobuzPreviewReading: Sendable {
    func scope() async throws -> AccountScope
    func candidates(for media: Media) async throws -> [CatalogItem]
    func savedIDs(kind: MediaKind) async throws -> Set<String>
    func playlists() async throws -> [RemotePlaylist]
    func playlistTracks(id: String) async throws -> [String]
}
```

### Deliverables and verification

Show counts by playlist and category, plus distinct destination additions. Reconcile every source row to a proposed addition, an existing item, a match needing review, an unavailable or unsupported item, or a deferred read. Show missing coverage separately when the full source count cannot be verified. The CSV includes all captured rows with source category, playlist and position where applicable, the proposed Qobuz item, status, and reason.

| Path | Planned work |
| --- | --- |
| MusicImport/Services/AppleMusicClient.swift | Full paginated inventory through MusicKit alongside the pilot sample readers |
| MusicImport/Import/ImportModels.swift, MusicImport/Import/FullImportPreview.swift | Read interface, coverage and result models, catalog matching and destination comparison |
| MusicImport/Storage/ImportStore.swift | Local preview checkpoints through the existing SQLite store |
| MusicImport/App/ImportModel.swift, MusicImport/App/ImportView.swift, MusicImport/App/FullImportPreviewView.swift | Start and resume the full scan, review matches, and export the complete preview |
| MusicImport.xcodeproj/project.pbxproj, MusicImportTests/PilotTests.swift | Add the new sources to the Xcode target and exercise multi-page reads and reconciliation with fixtures |

- [x] Implement paginated capture for playlists, ordered occurrences, explicit favorites, and saved albums. Fixtures cover repeated occurrences, missing flags, empty and unreadable playlists, a repeated cursor, and an interrupted page.
- [x] Implement the read-only Qobuz comparison and local checkpoints. Fixtures cover catalog lookup reuse, same-title playlist collisions, duplicate favorite reasons, rate limiting, and account mismatch.
- [x] Present the report with counts and local CSV export. The preview operates through the read-only interface and produces no approval batch. Fixture results reconcile all captured rows.
- [x] Run the signed build on neurolambda using the verified Apple Music and Qobuz accounts. All 26 playlist counts matched their API totals, and the CSV preserved 7,143 ordered entries, including repeated occurrences, across 24 multi-page playlists and two single-page playlists. It also covered 2,367 saved albums, 1,256 favorite songs after reconciling **Lieblingstitel**, 22 favorite albums, and 26 favorite artists. All 9,412 catalog lookups completed. The Qobuz playlist and favorites reads agreed before and after the scan. Folder paths are unverified. All 26 playlist proposals require review because Apple Music supplied no ISRCs in the playlist responses. The [local CSV](.build/Apple%20Music%20to%20Qobuz%20Preview%20-%20Reconciled.csv) contains 10,814 source rows and the full comparison.
- [x] Enrich the captured playlist entries with catalog ISRCs and rerun matching. Apple returned catalog links for 6,454 of 7,143 entries and ISRCs for 6,240. The strict match count rose from zero to 2,034. The updated preview proposes 1,798 ordered playlist entries across 25 playlists and holds 236 matched entries in the same-title **Favorites** playlist collision. Playlist order and source rows stayed identical. Qobuz’s readbacks agreed before and after the rerun. [Updated CSV](.build/Apple%20Music%20to%20Qobuz%20Preview%20-%20Catalog%20ISRCs.csv), [Apple Music catalog song lookup](https://developer.apple.com/documentation/applemusicapi/get-multiple-catalog-songs-by-id)
- [x] Review the 2,835 unresolved playlist entries with same-ISRC candidates on neurolambda. Matching the Apple Music and Qobuz release barcodes verified 2,101 additional entries, and 734 still need review. The preview now has 4,135 selected entries, with 3,648 proposed across 25 playlists and 487 held by the existing **Favorites** playlist collision. Playlist order and previous selections were preserved. Qobuz’s readbacks agreed before and after the review. [Updated CSV](.build/Apple%20Music%20to%20Qobuz%20Preview%20-%20Verified%20Releases.csv)

## Approved Qobuz playlist import

- [x] Apply the 3,648 approved track entries to 25 new private playlists. Skip the existing **Favorites** playlist and all unresolved entries. Use the approved titles **Midnight Ride Mellow LoFi Driving Beats** and **80s Night Drive** after Qobuz failed to save a title containing an emoji.
- [x] Read back every Qobuz track ID in order and verify each playlist is private. All 25 sequences match the approved preview, including repeated tracks. The pre-existing playlists and Qobuz favorites match their preflight reads. [Verification CSV](.build/Qobuz%20Playlist%20Import%20Verification.csv)

## Approved Qobuz favorites and saved albums import

- [x] Apply the 641 approved favorites on neurolambda. The live preflight confirmed that all 363 track, 255 album, and 23 artist IDs were absent. Five albums qualified as both saved and favorited in Apple Music and were added once. Unresolved items and existing Qobuz favorites were excluded. [Approved preview](.build/Qobuz%20Favorites%20and%20Saved%20Albums%20-%20Proposed%20Additions.csv)
- [x] Read back the three Qobuz collections and verify every approved ID and every pre-existing favorite. The resulting collections contain 1,315 tracks, 261 albums, and 24 artists. [Verification CSV](.build/Qobuz%20Favorites%20Import%20Verification.csv)

## 30-minute two-way sync

Run the signed macOS app in the logged-in user session on neurolambda. The first milestone previews changes in both directions for artist follows and explicit track and album favorites. These are native preference signals that the app can carry between services. Apple documents favorites as an input to Home recommendations. Qobuz documents listening and followed artists as inputs to personalization, including followed artists for Release Watch. [Apple Music favorites](https://support.apple.com/en-ca/111118), [Qobuz personalization](https://help.qobuz.com/en/articles/909191-what-will-i-find-on-the-home-page)

### Scope and baseline

| Collection | Preview behavior |
| --- | --- |
| Artist follows | Compare Apple Music artist favorites with Qobuz followed artists. Show verified additions in either direction and report unfollows for review. |
| Explicit track and album favorites | Compare verified catalog identities and explicit favorite state on each service. Reconcile Apple Music's Favorite Songs playlist with its favorite flags. Treat an omitted flag as unknown. |
| Saved albums | Keep Apple Music library membership distinct from its favorite flag. Record earlier Qobuz album additions that came solely from Apple Music saved albums as import provenance. Hold them out of reverse favorite proposals. Qobuz exposes current favorite membership, so an album that stays favorited after the import needs explicit user review before it can count as a new preference. |
| Playlists | Report explicitly favorited playlists as deferred coverage. Playlist favorites, follows, membership, and order need their own mapping review. |

Playback history, play counts, and history collection are outside this plan.

Take a fresh baseline from both accounts after the completed import. Use the import reports and saved preview to recover verified identity mappings and provenance. Show differences that already exist at baseline separately from edits first observed on later polls. Treat ambiguous or missing provenance as a review item when it affects a reverse proposal.

### Polling and change detection

1. Provide **Preview Now** and an opt-in **Preview Every 30 Minutes** mode. Reuse the app's Launch at Login setting. Run one cycle at a time. On launch or wake, run one catch-up cycle if due. Show the last successful check, the next check, and any connection issue.
2. Read Apple Music through MusicKit. Reuse the paginated library reads for explicit track, album, and artist favorites, plus the verified Favorite Songs playlist. Read the album library only as needed for explicit favorite coverage. Keep the saved membership field available separately. Avoid loading every playlist's contents for a favorites check.
3. Use Qobuz's `user/lastUpdate` to decide which favorite categories need a fresh read. A read-only probe on neurolambda confirmed track, album, and artist timestamp fields and exact agreement between the compact favorite ID read and paginated collections at the current library size. Fall back to pagination when a hint is absent, a compact read may be incomplete, or a full reconciliation is due. Run a full reconciliation at least daily even when timestamps have stayed the same. [Captured Qobuz API behavior](https://github.com/arthursoares/qobuz_tidal_api_client/blob/main/docs/api-spec.md#favorites--library-management-4-endpoints)
4. Compare each complete collection with its previous complete snapshot from the same account and storefront. Classify additions, removals, already present matches, conflicting edits, and unavailable or ambiguous matches. Retain the last good snapshot when a page fails, a favorite flag leaves coverage uncertain, or the account changes. Hold affected proposals and honor retry intervals. Require a fresh baseline review after an account or storefront change.
5. Reuse approved catalog mappings in both directions. For new matches, use ISRC and release evidence for tracks, UPC and consistent release metadata for albums, and corroborating catalog evidence or a reviewed identity for artists. Use each destination's storefront and hold conflicting matches. Persist snapshots, mappings, and preview rows in the existing SQLite store under a separate sync key. Carry unresolved or pending review rows forward while using fresh snapshots to detect later edits.

Keep the preview worker on read-only interfaces. It should produce a comparison report and checkpoint local state. Show counts and match evidence by direction, category, and status. Export the same itemized results as CSV.

```swift
// After verifying account, storefront, and coverage
let additions = current.ids.subtracting(previous.ids)
let removals = previous.ids.subtracting(current.ids)
```

### Delivery and approval

| Path | Planned work |
| --- | --- |
| MusicImport/Services/AppleMusicClient.swift, MusicImport/Services/QobuzClient.swift | Reuse favorite reads, add the Qobuz timestamp and ID reads, and expose coverage per collection |
| MusicImport/Import/FavoritesSyncPreview.swift, MusicImport/Storage/ImportStore.swift | Account-scoped snapshots, diffs, match evidence, and local preview state |
| MusicImport/App/ImportModel.swift, MusicImport/App/ImportView.swift, MusicImport/App/FavoritesSyncView.swift | Opt-in scheduling, manual preview, status, and CSV export |
| MusicImport.xcodeproj/project.pbxproj, MusicImportTests/PilotTests.swift | Include the new files and exercise preview and scheduler behavior with fixtures |

- [x] Implement scoped reads, baseline creation, and deterministic diffs. Fixtures cover missing flags, interrupted pagination, account changes, duplicate IDs, and earlier saved-album imports.
- [x] Implement manual and scheduled read-only previews and enable the 30-minute schedule on neurolambda. The app reloads the baseline after restart. Scheduler fixtures cover the 30-minute interval, wake catch-up timing, and provider backoff.
- [x] Run the signed preview on neurolambda in both directions. The repeat live read found no changes since the baseline. Five pre-existing Qobuz track favorites qualify as Apple Music proposals, and 250 Qobuz favorites from the saved-album import are held out of reverse proposals. The preview issues read requests only. [Live preview CSV](.build/Apple%20Music%20and%20Qobuz%20-%20Favorites%20Sync%20Preview.csv)
- [x] Verify that live comparisons detect new favorites and follows in both directions. The read-only comparison picked up the Imany favorites on Apple Music and the Morphine favorites on Qobuz before their approved writes.
- [x] Run the approved five-track Qobuz → Apple Music pilot on neurolambda. Apple Music required one song ID per request. Favorite Songs readback verified all five additions, and the next preview marked each track already present in both directions. Qobuz favorites stayed unchanged and the 30-minute schedule remained read-only. [Per-track verification](.build/Apple%20Music%20Five%20Favorites%20-%20Pilot%20and%20Preview%20Verification.csv)

## 30-minute sync for verified additions

Extend the signed app on neurolambda from previews to opt-in additions in both directions. Eligible signals are explicit track favorites, explicit album favorites, and artist follows. Keep removals, unfollows, conflicts, and ambiguous matches in review. Keep saved albums separate from explicit favorites, including the 250 Qobuz album favorites that came solely from the initial saved-album import. Playlist changes and play history are outside this phase.

### Start with a small Apple Music → Qobuz pilot

1. Run **Preview Now** and pick one to five verified proposals from Apple Music to Qobuz, prioritizing newly observed track favorites. Show the source and destination catalog IDs, recording or release evidence, and current destination status for each. The latest exported preview after the reverse pilot contains no eligible proposals. If that still holds, leave the schedule in preview mode and use the next qualifying user favorite. [Latest preview CSV](.build/Apple%20Music%20and%20Qobuz%20-%20Favorites%20Sync%20Preview.csv)
2. Obtain approval for the exact list, then apply those additions once. Recheck that each item is still an explicit Apple Music favorite, the account and storefront scopes still match, and the exact Qobuz favorite is absent. If it already exists, report it as already present. Keep the 30-minute job read-only during the pilot.
3. Read back the Qobuz favorites by ID, compare the affected collections with preflight, and rerun the two-way preview. Each applied item should appear as **Already present** in both directions. Confirm the preview produces zero reverse additions for these items. Report any partial or unverified result before asking for recurring sync approval.

### Apply and verify additions safely

- Keep the preview on its read-only interfaces. Add a separate runner for favorite additions with a durable SQLite record keyed by both connected accounts, storefronts, direction, collection, and catalog IDs. Persist the exact intent before sending the request. Record **Already present**, **Verified**, **Awaiting readback**, or **Needs review** from what the providers return. Keep proposals and pending writes independently of the observation checkpoints so a later successful scan preserves work awaiting review.
- Require complete, fresh reads for an eligible addition. Recheck the source favorite and the matching destination state immediately before dispatch. If the destination previously removed the mapped favorite, hold the item until an explicit review resolves that removal. Treat scope changes, gaps in coverage, stale or conflicting mappings, and unknown favorite flags as review conditions.
- Serialize account-pair writes and dispatch one favorite at a time. Reuse the Qobuz favorite writer. Use one catalog ID per Apple Music request, as verified in the earlier pilot. After a response, timeout, or restart, read the destination before retrying. An accepted response alone leaves the intent awaiting readback. If the state is still uncertain, keep it in review. [Apple Music favorite write API](https://developer.apple.com/documentation/applemusicapi/add-resource-to-favorites)
- Use the confirmed catalog mapping and verified write to recognize the resulting destination observation. Update the preview with the readback so it shows the item as present on both services. Consume only the effect of the verified operation. Keep unrelated user changes visible, and hold a later removal instead of restoring the favorite automatically.

### Enable recurring additions after pilot review

Keep the 30-minute cadence, one catch-up cycle after a missed interval, and the existing daily full reconciliation. Add explicit **Preview Only** and **Sync Verified Additions** modes, defaulting to **Preview Only**. Enable writes only after the Apple Music → Qobuz pilot is verified and the user approves enabling them. Start with the direction and collection combinations verified on the signed build. The earlier Qobuz → Apple Music pilot verified track favorites in that direction. Prove native album and artist writes by readback before enabling those collections for recurring writes.

Only verified additions first observed after the baseline become eligible for recurring apply. Keep historical differences and held items visible for review. Bound writes initially to five additions per cycle and carry any remaining verified proposals forward. Show the next check, the last verified additions, and pending or held items. Switching to **Preview Only** stops new requests and allows read-only reconciliation of any request already sent. Honor provider backoff.

| Path | Planned work |
| --- | --- |
| MusicImport/Import/FavoritesSyncPreview.swift, MusicImport/Import/FavoritesSyncRunner.swift, MusicImport/Storage/ImportStore.swift | Eligible addition selection, scoped write intents, recovery, removal holds, and echo checks |
| MusicImport/Services/AppleMusicClient.swift, MusicImport/Services/QobuzClient.swift | Separate favorite write entry points and exact membership readback |
| MusicImport/App/ImportModel.swift, MusicImport/App/FavoritesSyncView.swift | Pilot review, recurring mode, and per-item outcome display |
| MusicImport.xcodeproj/project.pbxproj, MusicImportTests/PilotTests.swift | Include the runner and verify approval, backoff, incomplete reads, restart, and duplicate prevention |

- [x] Implement and test the additions-only pilot path and durable readback. The signed build and 16 fixture checks passed. The existing verified Qobuz → Apple Music track pilot is recorded in the account-pair journal.
- [x] Apply the approved Apple Music → Qobuz pilot on neurolambda. Qobuz readback verified Imany’s “My Own Story (Live in Tbilissi 2026)” at track ID `471103965`. The 09:52 CET comparison marked it already present in both directions and confirmed the journal entry.
  - The signed preflight at 00:35 CET on 7 December 2026 found zero eligible Apple Music → Qobuz proposals while the schedule was in **Preview Only**. [Preflight CSV](.build/Apple%20Music%20and%20Qobuz%20-%20Favorites%20Sync%20Preview.csv)
- [x] Enable the approved recurring writes and verify a scheduled cycle. Both directions are live for track favorites, album favorites, and artist follows. A closed-window cycle completed at 10:16 CET with zero proposed additions and no new writes.
  - The user approved recurring additions and supplied Imany and Morphine album and artist samples. Reuse the existing readback and reverse-check requirements before enabling each combination. The two catalogs return the same Imany album barcode with different zero padding, so the matcher now uses the normalization from the initial import.
  - Verified Imany’s album and artist in Qobuz, and Morphine’s album and artist in Apple Music. Both catalogs link the matched `Cocoon` release to the specific Morphine artist IDs. The 10:09 CET comparison showed zero proposed additions and the journal confirmed all five rollout additions. Enabled all six direction and category combinations and confirmed the policy persisted across the signed update.

## Dual Records icon and menu bar mode

Apply the selected Dual Records art to the signed Music Import bundle, then add menu bar mode. Keep the existing app identity, macOS minimum, connected accounts, and sync configuration. See the [presentation research](research.md#live-favorites-rollout-and-macos-presentation).

### Package the icon

Create `MusicImport/AppIcon.icon` in Icon Composer with the same two overlapping records in both appearances. Use forest-green records on cream for the default and cream records on deep green for dark. Build a simple foreground layer from the selected concept so the symbol stays crisp at Dock size. Leave the outer app icon mask to macOS. Add the document to the Xcode app target and select it as the primary icon in Debug and Release. Inspect the built bundle for the pre-Tahoe fallback.

### Keep the app available after closing the window

- Add a native SwiftUI menu bar extra with **Open Music Import**, the current sync status and next check, and **Quit Music Import**. Use a monochrome template of the records so it remains legible over the menu bar. Keep the existing main window, navigation, and controls.
- Start the single `ImportModel` from the application lifecycle and pass it to both scenes. Keep window startup, MusicKit authorization, the saved baseline, and the 30-minute scheduler on their existing paths. Leave current Launch at Login behavior in place.
- Track the main window with a narrowly scoped AppKit window lifecycle observer. Closing it sets the process to accessory mode while keeping the menu bar extra. Reopening switches to regular mode and orders the existing window forward, including when minimized. Use SwiftUI’s `openWindow(id:)` only when there is no main window. Handle closing separately from minimizing, hiding, or dismissing a sheet. A valid Qobuz callback should restore the Accounts window if necessary. [SwiftUI openWindow](https://developer.apple.com/documentation/swiftui/openwindowaction)

The scene structure retains the existing window ID and uses the system menu:

```swift
MenuBarExtra {
    Button("Open Music Import", action: openMainWindow)
    Divider()
    Button("Quit Music Import", action: quitApplication)
} label: {
    Label("Music Import", image: "DualRecordsMenuBar")
}

Window("Music Import", id: "import") {
    ImportView(model: appDelegate.model)
}
.defaultLaunchBehavior(.presented)
```

| Path | Planned work |
| --- | --- |
| `MusicImport/AppIcon.icon`, `MusicImport.xcodeproj/project.pbxproj` | Package the default and dark app icon |
| `MusicImport/App/MusicImportApp.swift`, `MusicImport/App/ImportModel.swift`, `MusicImport/App/ImportView.swift` | Own the model at launch, add the menu bar scene, and handle main window activation and sign-in return |
| `MusicImport/App/Assets.xcassets`, `MusicImport.xcodeproj/project.pbxproj`, `Package.swift` | Bundle the template status icon and keep the SwiftPM development build working |

- [x] Build and sign the icon change. Xcode compiled separate Aqua and Dark Aqua icon stacks, rendered both approved colors, and included `AppIcon.icns` for macOS 15.
- [x] Add menu bar mode with **Open Music Import**, sync status, next check, and explicit Quit. Deployed the signed build to its existing path on neurolambda.
  - Verified the red button and Command-W switch the running process to macOS accessory mode. Reopening restored the same process to regular mode, minimize kept regular mode, and Command-Q terminated the process. The user confirmed opening from the menu bar. A fresh Qobuz sign-in return remains to be tested.
- [x] Verify the restored account pair, sync mode, and closed-window schedule. Staged one local last-check marker to exercise startup catch-up. The timer started at 10:15 CET and completed at 10:16 CET while the same process stayed in accessory mode. The verified policy and ten journal records were intact and the next check remained on the 30-minute schedule.

## Production rollout on neurolambda

Promote Music Import to a private, versioned macOS release installed at `/Applications/Music Import.app`. Production covers the six live additions paths for explicit track favorites, explicit album favorites, and artist follows. Keep the 30-minute interval, five-addition cycle limit, and existing full reconciliation, exact-match and removal review rules. See the [production readiness notes](research.md#production-readiness-on-neurolambda).

### Prepare the release and the recovery controls

- Build the Xcode Release configuration with the existing Apple Development identity, team, MusicKit bundle ID, URL scheme, and entitlements. Increment the bundle build number. Verify the signed package and compare its designated requirement with the working Debug build. Check the light and dark Dual Records icon variants and the menu bar image in the actual Release bundle. Use this same-team build for neurolambda.
- Put the pinned Qobuz browser helper dependencies at a stable local path. Keep Chrome, Node, and the configured Playwright path available even if the source checkout moves. Validate the existing Keychain session and a user-led Qobuz reconnect from the installed app. Show a clear reconnect action when the web session expires and confirm the account pair before resuming writes.
- Extend the existing sync status in the menu and Favorites window with the last complete check, the next check or retry time, and the reason a run is blocked. Show pending write readback and active proposals separately from historical review counts. Provide a read-only recheck for a pending write. If a reviewed item must be closed without conclusive readback, retain its intent and suppress replay. Keep the existing account-pair write lock.
- Update the README to describe the installed release, how to find it in the menu bar, how to reconnect either service, and how to switch to **Preview Only**. Document the same-user login requirement and how to read the sync status. Confirm neurolambda’s sleep settings suit the existing schedule.

### Cut over and verify the installed app

1. Record the live policy and build number for comparison after installation. Switch the working build to **Preview Only**, reconcile pending writes, quit the Debug app, and take a consistent SQLite backup. Keep credentials in Keychain.
2. Install and launch the signed Release as the only running instance. Verify the saved baseline and newest write journal, MusicKit library access, the intended Qobuz account and storefront, and that a complete comparison succeeds in **Preview Only**. Resolve account or signing changes before enabling writes.
3. Register the installed app with **Launch at Login** and verify macOS reports it enabled. Confirm one ordinary logout and login at an agreed time. Check there is one process and one scheduled job. With the window closed, observe one normal 30-minute cycle. Confirm the menu bar can reopen the same app.
4. Re-enable the six verified paths when the preflight is clear. During the first day of normal polling, verify a genuine new matching favorite reaches its destination, confirm the next comparison does not propose it back, and check the journal for pending or duplicate writes. If there are no new eligible favorites during that period, record the idle cycles and verify the next naturally occurring addition.

### Recover or roll back

Test a provider outage, rate limit, expired session, and restart during an uncertain write using fixtures. The next check should respect backoff, preserve the last complete comparison, and read the destination for any pending intent. Keep an item held while its outcome is uncertain. If a live write is blocked, show the affected item and allow the operator to pause new writes while readback continues. For rollback, pause writes and use the prior signed build with the newest compatible database. If the prior build cannot read the latest journal, keep writes paused until those intents reconcile. Use the pre-cutover backup for recovery only after reconciling any later service changes.

| Path | Planned work |
| --- | --- |
| `MusicImport.xcodeproj/project.pbxproj`, `MusicImport/Info.plist`, `scripts/` | Version and package a private Release with a stable helper setup |
| `MusicImport/App/MusicImportApp.swift`, `MusicImport/App/ImportModel.swift`, `MusicImport/App/FavoritesSyncView.swift` | Surface sync health, backoff, and reconnect actions at the existing entry points |
| `MusicImport/Import/FavoritesSyncRunner.swift`, `MusicImportTests/PilotTests.swift` | Verify recovery and reviewed hold handling without replay |
| `README.md` | Document installation, login behavior, verification, and rollback |

- [x] Build and verify the signed Release and icon assets. The installed Release uses the working Debug signing identity and includes both Dual Records appearances and the macOS 15 fallback. Build 5 includes the reconnect and window lifecycle fixes.
- [x] Implement and fixture-test sync health and pending-write recovery. All 17 Swift fixtures and five Qobuz helper tests passed. The pinned Qobuz helper is in Application Support and uses the installed Node.js version.
- [x] Back up local state and verify the installed build with **Preview Only**.
  - Paused Debug and backed up SQLite with an integrity check before installing the signed Release. The installed app verified MusicKit and read 263 Qobuz album favorites from the existing Keychain session.
  - The user completed Qobuz reconnect and reported slow, unclear progress and a second window on return. The installed app uses a single SwiftUI window with a menu bar primary scene. Reconnect progress appears in Accounts and the account and favorite-access checks run together. The live read-only check verified the expected Qobuz account in under one second. A complete library scan still runs during scheduled checks.
- [x] Verify reopening and a normal closed-window cycle on the installed Release. The 10:45 CET timer completed at 10:46 CET with the same accessory-mode process, both account scopes, zero proposals, and the unchanged journal. Build 5 retained a single window across two test completion URLs and switched the same process back to accessory mode on the second close.
- [ ] Verify launch after an ordinary macOS logout and login.
  - Registered the installed app and confirmed macOS enabled Launch at Login. The actual logout and login test is deferred at the user's request. Neurolambda is configured to stay awake when its display sleeps.
- [x] Enable all six verified additions paths on the installed Release with the 30-minute scheduler.
- [x] Verify a new real addition and reverse-echo check after cutover. The production app copied Sascha Braemer’s “Go Loco” from Qobuz to Apple Music on 7 December 2026. The follow-up marked it already present on both services and found zero proposals.

## Production-only Music Import

Reduce the installed app to **Sync** and **Accounts**. Open **Sync** by default. This is the daily-use interface for the approved Apple Music ↔ Qobuz track favorites, album favorites, and artist follows. See the [dependency notes](research.md#production-only-navigation-and-sync-controls).

### Remove the setup workflow from the app

- Remove **Sources**, **Preview**, **Full Import Preview**, and **Pilot** from the sidebar. Remove the manual pilot sheets, proposal filters and tables, CSV preview, manual baseline reset, and developer launch arguments for the retired import screens. Remove the old **Qobuz Read Check** form from Accounts. Keep the two account connections and **Launch at Login** together there.
- Build **Sync** around **Sync Now**, **Pause Sync** or **Resume Sync**, the last successful check, and the next scheduled check or retry. Show an actionable message for a disconnected account, provider backoff, or an unresolved write. Give a write blocker a direct link to its recovery controls in **Advanced**.
- Add a collapsed **Advanced** section inside **Sync**. Show per-service coverage and collection counts, enabled sync directions, the last attempt and provider retry time, and recent verified or held write details with their evidence. Put **Recheck Readback** and **Review and Close** here for outstanding write intents. Keep the report local and use the app's sanitized errors. Retire the pilot and full-preview tables.
- Keep the menu bar limited to opening the app, current sync status, pause or resume, and quit. Preserve the single-window foreground behavior. Update the README for everyday operation.

### Route manual and scheduled sync through the same safe path

- Keep the 30-minute schedule and five-addition cap. **Sync Now** and the timer use the same serialized production run. If a run is already active, coalesce the request. Both paths check the scoped policy, complete snapshots, exact matches, backoff, preflight membership, and journal before dispatch.
- **Pause Sync** clears effective write permission before new requests can go out. Let already dispatched writes finish readback. A paused app offers recovery for outstanding intents and blocks manual and scheduled additions. **Resume Sync** revalidates the connected accounts and coverage before restoring their verified permissions. Preserve a disabled schedule, an empty policy, or any narrower approval on upgrade.
- Keep the current account-pair checkpoint, mappings, Favorite Songs source reference, saved-album provenance, and write history. Load the legacy import metadata only where recurring sync uses it. Stop loading or running the old one-way batch in the application. Leave its report and original database entries available for rollback and diagnostics. Hold writes if identity or essential sync metadata cannot be verified.

A single production entry point should express the distinction between an active sync and readback recovery:

```swift
Button("Sync Now") { model.syncNow() }
    .disabled(!model.canSyncNow)
Button(model.isSyncPaused ? "Resume Sync" : "Pause Sync") {
    model.isSyncPaused ? model.resumeSync() : model.pauseSync()
}
```

| Path | Planned work |
| --- | --- |
| `MusicImport/App/ImportView.swift`, `MusicImport/App/FavoritesSyncView.swift`, `MusicImport/App/MusicImportApp.swift` | Replace setup navigation with Sync and Accounts, add collapsed Advanced diagnostics, and simplify menu bar status |
| `MusicImport/App/ImportModel.swift`, `MusicImport/Import/FavoritesSyncRunner.swift`, `MusicImport/Storage/ImportStore.swift` | Retire app startup for legacy batches and share the production sync path across timer and button |
| `MusicImportTests/PilotTests.swift`, `README.md`, `MusicImport/Info.plist` | Test production behavior, document everyday operation, and version the signed update |

- [x] Remove retired screens, labels, and app entry points. The signed release opens on Sync with Accounts as the other sidebar section. The Qobuz return callback still selects Accounts.
- [x] Verify Advanced is collapsed on launch and shows current coverage, directions, and write history when opened. The pending-write shortcut opens the same disclosure, with readback and close controls available when there is an outstanding intent.
- [x] Verify a manual sync and a scheduled sync share the same run guard. The installed app disabled Sync Now during an active run and stayed paused across a restart. Fixture tests verified pause between writes, persistence of approved directions, and pending-write recovery without replay.
- [x] Verify the existing database and all six approved directions survive the upgrade. The old import records are byte-for-byte identical to the backup and startup no longer loads or dispatches their batch. The current snapshot retains the 250 saved-only markers.
- [x] Install signed build 7 on neurolambda. The 12:17 CET scheduled check completed in menu bar mode. **Sync Now** subsequently copied Sascha Braemer’s “Go Loco” from Qobuz to Apple Music. Destination readback verified it and the 12:24 CET comparison marked it already present on both services with zero proposals.

## Last sync failure in Advanced

Add **Last sync failure** under the existing **Sync → Advanced** disclosure. Show when the check failed, the service and operation that failed, and a concise error for each affected service. Use Apple Music, Qobuz, or a local app error based on where the error occurred. A failed Apple Music token request can show **Apple Music · Authorization** and **HTTP 500** when MusicKit exposes the status. Show a clear token-request error when MusicKit supplies only a generic failure. Local failures show the relevant operation without assigning them to a music service.

Show **Next retry** using the same `favoritesNextCheck` date used to schedule the timer. Show the retry in progress while checking, and explain when sync is paused or needs a connection before it can retry. If provider backoff applies, the next retry date reflects the later of backoff and the normal 30-minute schedule. Leave the schedule, backoff, write eligibility, and readback behavior as they are.

Store just the latest failed check for the current account pair in the existing SQLite state table. A new failure replaces the prior failure and groups duplicate collection errors. A subsequent fully successful check records its recovery time, which replaces the retry label for that historical incident. The record remains visible after recovery, after closing the window, and after app restart. Databases without a diagnostic entry continue to load normally.

```swift
struct FavoritesSyncFailure: Codable, Sendable {
    let attemptedAt: Date
    let issues: [FavoritesSyncIssue]
    var recoveredAt: Date?
}
```

Attach provider and operation context at the calls that perform account validation, favorites reads, matching, writes, or readback. Read both returned provider results for partial collection failures. Use the existing journal for write details and preserve the original error for rate-limit, authorization, and cancellation handling. Capture only safe summaries from recognized errors and select a concise fallback for opaque errors. Include an HTTP or network error code when available. Skip canceled attempts and keep the last incident through a retry that has yet to finish. Recovery requires complete reads and completion of the applicable write and verification stages.

| Path | Planned work |
| --- | --- |
| `MusicImport/Import/FavoritesSyncPreview.swift`, `MusicImport/Import/FavoritesSyncRunner.swift` | Attribute returned partial results and thrown sync failures at their service boundary |
| `MusicImport/Services/AppleMusicClient.swift`, `MusicImport/Services/QobuzClient.swift`, `MusicImport/Import/ImportModels.swift` | Identify token retrieval failures and preserve available HTTP and network codes |
| `MusicImport/Storage/ImportStore.swift`, `MusicImport/App/ImportModel.swift` | Save and restore the latest failure and recovery per account pair and reuse the scheduler’s retry date |
| `MusicImport/App/FavoritesSyncView.swift` | Show failure, error, and retry or recovery in the native Advanced disclosure |
| `MusicImportTests/PilotTests.swift`, `MusicImport/Info.plist` | Exercise diagnostics, preserve scheduler and write behavior using fixtures, and version the signed update |

- [x] Verify Apple Music token failure, Qobuz HTTP and rate-limit errors, partial reads, and destination readback errors report the correct operation and service. The offline render fixture also verified MusicKit’s opaque-error fallback and that diagnostic encoding excludes the original secret-bearing error text.
- [x] Verify the normal 30-minute retry, later provider backoff, paused and disconnected states, and a successful retry. The Swift fixtures verified cancellation retains the prior diagnostic.
- [x] Verify the latest failure and recovery survive reopening the database, and diagnostics for one pair are absent when loading another. The store fixture opened an existing snapshot without a diagnostics row and saved the first failure.
- [x] Deploy signed build 8 on neurolambda, with a verified SQLite backup and the prior signed build available for rollback. The offline SwiftUI fixture showed retry and recovery. The installed app started its scheduled check at 12:49 CET on 9 December 2026 and completed both provider reads at 12:50 CET, with all 11 write records verified and zero pending readbacks.
