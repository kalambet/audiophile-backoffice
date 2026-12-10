import Foundation
#if SWIFT_PACKAGE
import MusicImportCore
#else
import Testing
@testable import MusicImport
#endif

struct PilotTests {
    #if !SWIFT_PACKAGE
    @Test
    #endif
    func favoritesRunnerJournalsThenReadsBackWithoutReplay() async throws {
        let fixture = try await favoritesPilotFixture()
        defer { try? FileManager.default.removeItem(at: fixture.folder) }
        let runner = FavoritesSyncRunner(store: fixture.store, readbackDelays: [.zero])
        let target = FavoriteWriteFixture(account: fixture.preview.qobuz, failure: .lostAfterAdd,
                                          store: fixture.store, pair: fixture.preview.accountPair)
        let draft = try required(fixture.preview.pilotDraft(source: .apple, journal: FavoritesWriteJournal()))
        let approved = Set(draft.items.map(\.id))
        let pending = try await runner.apply(draft, selecting: approved, current: fixture.preview,
            apple: fixture.apple, qobuz: target, favoriteSongsPlaylistID: nil)
        try check(pending.records.map(\.status) == [.awaitingReadback])
        let relaunched = FavoritesSyncRunner(store: fixture.store, readbackDelays: [.zero])
        let recovered = try await relaunched.reconcile(current: fixture.preview, apple: fixture.apple,
            qobuz: target, favoriteSongsPlaylistID: nil)
        try check(recovered.records.map(\.status) == [.verified])
        try check(recovered.verifiedLanes.isEmpty)
        _ = try await relaunched.apply(draft, selecting: approved, current: fixture.preview,
            apple: fixture.apple, qobuz: target, favoriteSongsPlaylistID: nil)
        let calls = await target.writes
        try check(calls == ["track"])
    }

    #if !SWIFT_PACKAGE
    @Test
    #endif
    func uncertainWriteStaysHeldUntilReviewedAndCannotReplay() async throws {
        let fixture = try await favoritesPilotFixture()
        defer { try? FileManager.default.removeItem(at: fixture.folder) }
        let pair = fixture.preview.accountPair
        let target = FavoriteWriteFixture(account: pair.qobuz, failure: .lostBeforeAdd, store: fixture.store, pair: pair)
        let draft = try required(fixture.preview.pilotDraft(source: .apple, journal: FavoritesWriteJournal()))
        let item = try required(draft.items.first)
        let runner = FavoritesSyncRunner(store: fixture.store, readbackDelays: [.zero])
        _ = try await runner.apply(draft, selecting: [item.id], current: fixture.preview, apple: fixture.apple,
                                   qobuz: target, favoriteSongsPlaylistID: nil)

        let restarted = FavoritesSyncRunner(store: fixture.store, readbackDelays: [.zero])
        let pending = try await restarted.reconcile(current: fixture.preview, apple: fixture.apple,
                                                    qobuz: target, favoriteSongsPlaylistID: nil)
        try check(pending.pendingReadbacks.map(\.id) == [item.id])
        for failure in [FavoriteWriteFixture.Failure.expired, .outage, .unknown] {
            let unavailable = FavoriteWriteFixture(account: pair.qobuz, failure: failure)
            do {
                _ = try await restarted.closePendingReadback(item.id, pair: pair, apple: fixture.apple,
                                                            qobuz: unavailable, favoriteSongsPlaylistID: nil)
                try check(false)
            } catch ImportProblem.unauthorized, ImportProblem.response(503), ImportProblem.incomplete {}
            try check(fixture.store.favoritesWriteJournal(pair).pendingReadbacks.map(\.id) == [item.id])
            try check(await unavailable.writes.isEmpty)
        }

        let closed = try await restarted.closePendingReadback(item.id, pair: pair, apple: fixture.apple,
                                                             qobuz: target, favoriteSongsPlaylistID: nil)
        try check(closed.pendingReadbacks.isEmpty)
        try check(closed.records.map(\.status) == [.review])
        try check(closed.records.map(\.addition) == [item])
        try check(!closed.permits(item))
        _ = try await restarted.apply(draft, selecting: [item.id], current: fixture.preview, apple: fixture.apple,
                                      qobuz: target, favoriteSongsPlaylistID: nil)
        try check(await target.writes == ["track"])
    }

    #if !SWIFT_PACKAGE
    @Test
    #endif
    func favoritesRunnerHoldsRemovedAndUnknownFavoritesAndSkipsExisting() async throws {
        for scenario in ["removed-source", "unknown-target", "existing-target", "removed-target", "rate-limited"] {
            let fixture = try await favoritesPilotFixture()
            defer { try? FileManager.default.removeItem(at: fixture.folder) }
            let draft = try required(fixture.preview.pilotDraft(source: .apple, journal: FavoritesWriteJournal()))
            let runner = FavoritesSyncRunner(store: fixture.store, readbackDelays: [.zero])
            let source = scenario == "removed-source"
                ? FavoriteWriteFixture(account: fixture.preview.apple) : fixture.apple
            let target = FavoriteWriteFixture(account: fixture.preview.qobuz,
                ids: scenario == "existing-target" ? ["track"] : [],
                failure: scenario == "unknown-target" ? .unknown : scenario == "rate-limited" ? .rateLimit : .none,
                store: fixture.store, pair: fixture.preview.accountPair)
            var preview = fixture.preview
            if scenario == "removed-target" {
                preview.changes[0].status = .present
            }
            let journal = try await runner.apply(draft, selecting: Set(draft.items.map(\.id)), current: preview,
                apple: source, qobuz: target, favoriteSongsPlaylistID: nil)
            let expected: FavoriteWriteStatus = scenario == "existing-target" ? .present :
                scenario == "rate-limited" ? .awaitingReadback : .review
            try check(journal.records.map(\.status) == [expected])
            try check(journal.verifiedLanes.isEmpty)
            let calls = await target.writes
            try check(calls == (scenario == "rate-limited" ? ["track"] : []))
            if scenario == "rate-limited" {
                try check(journal.retryAt.map { $0 > .now } == true)
            }
        }
    }

    #if !SWIFT_PACKAGE
    @Test
    #endif
    func favoritesRunnerRequiresPilotAndFreshPreviewBeforeUsingScheduledWrites() async throws {
        let fixture = try await favoritesPilotFixture()
        defer { try? FileManager.default.removeItem(at: fixture.folder) }
        let runner = FavoritesSyncRunner(store: fixture.store, readbackDelays: [.zero])
        let target = FavoriteWriteFixture(account: fixture.preview.qobuz, store: fixture.store, pair: fixture.preview.accountPair)
        let pilot = try required(fixture.preview.pilotDraft(source: .apple, journal: FavoritesWriteJournal()))
        let disabled = try await runner.scheduled(current: fixture.preview, apple: fixture.apple, qobuz: target,
            favoriteSongsPlaylistID: nil)
        try check(disabled.records.isEmpty)
        let verified = try await runner.apply(pilot, selecting: Set(pilot.items.map(\.id)), current: fixture.preview,
            apple: fixture.apple, qobuz: target, favoriteSongsPlaylistID: nil)
        try check(verified.records.map(\.status) == [.verified])
        try check(verified.verifiedLanes.isEmpty)
        var preview = fixture.preview
        var qobuz = preview.qobuzRead
        let track = try required(preview.changes.first?.item.media)
        qobuz.collections[.track] = FavoriteCollection(
            [FavoriteItem(id: "track", catalogID: "track", label: track.label, media: track)], observed: 1)
        preview.observe(apple: preview.appleRead, qobuz: qobuz, at: .now)
        let confirmed = try await runner.confirmPreview(preview)
        let policy = try FavoritesWritePolicy.approved(journal: confirmed)
        try check(policy.lanes.count == 1)
        try check(preview.additions(afterBaseline: true, lanes: policy.lanes, journal: confirmed).isEmpty)
        try check(preview.changes.filter { $0.kind == .track }.allSatisfy { $0.status == .present })
        try fixture.store.saveFavoritesWritePolicy(policy, pair: preview.accountPair)
        let next = try await favoritesPilotFixture(sourceID: "a2", targetID: "track2")
        defer { try? FileManager.default.removeItem(at: next.folder) }
        let later = try await favoritesPilotFixture(sourceID: "a3", targetID: "track3")
        defer { try? FileManager.default.removeItem(at: later.folder) }
        var upcoming = next.preview
        upcoming.changes.append(contentsOf: later.preview.changes)
        let source = FavoriteWriteFixture(account: preview.apple, ids: ["a2", "a3"])
        await target.pauseAfterNextWrite()
        let scheduled = try await runner.scheduled(current: upcoming, apple: source, qobuz: target,
                                                    favoriteSongsPlaylistID: nil)
        try check(scheduled.records.map(\.status) == [.verified, .verified])

        let reopenedStore = ImportStore(file: fixture.folder.appendingPathComponent("pilot.sqlite"))
        let paused = try reopenedStore.favoritesWritePolicy(preview.accountPair)
        try check(paused.lanes.isEmpty)
        try check(paused.resuming(journal: scheduled).lanes == policy.lanes)
        let restarted = FavoritesSyncRunner(store: reopenedStore, readbackDelays: [.zero])
        _ = try await restarted.scheduled(current: later.preview, apple: later.apple, qobuz: target,
                                          favoriteSongsPlaylistID: nil)
        let calls = await target.writes
        try check(calls == ["track", "track2"])
    }

    #if !SWIFT_PACKAGE
    @Test
    #endif
    func legacyFavoriteSongsReferenceIsAccountScoped() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = ImportStore(file: folder.appendingPathComponent("sync.sqlite"))
        let apple = AccountScope(provider: .apple, account: "apple", storefront: "de", connection: "fixture")
        let other = AccountScope(provider: .apple, account: "different", storefront: "de", connection: "fixture")
        try check(store.favoriteSongsPlaylistID(for: apple) == nil)
        struct LegacyCheckpoint: Encodable {
            let apple: AccountScope
            let inventory: [String: String]
        }
        try store.put(LegacyCheckpoint(apple: apple, inventory: ["favoriteSongsPlaylistID": "favorite-songs"]),
                      key: "apple-qobuz.full-preview.v1")
        try check(store.favoriteSongsPlaylistID(for: apple) == "favorite-songs")
        try check(store.favoriteSongsPlaylistID(for: other) == nil)
    }

    private func favoritesPilotFixture(sourceID: String = "a1", targetID: String = "track") async throws -> (
        folder: URL, store: ImportStore, preview: FavoritesSyncPreview, apple: FavoriteWriteFixture
    ) {
        let read = FullPreviewFixture(rateLimitFirst: false, trackID: targetID)
        let qobuz = try await read.scope()
        let apple = AccountScope(provider: .apple, account: "apple", storefront: "de", connection: "fixture")
        let track = Media(kind: .track, title: "Song", artist: "Performer", album: "Album", isrc: "DEAAA0600001")
        var saved = FullInventory()
        saved.capturing = false
        var favorite = FullSourceGroup(id: "tracks", name: "Favorites", kind: .favoriteSongs)
        favorite.items = [FullSourceItem(sourceID: sourceID, catalogID: sourceID, media: track, label: track.label)]
        saved.groups = [favorite]
        let imported = try await FullImportPreview.scan(FullImportPreview(apple: apple, qobuz: qobuz, inventory: saved),
                                                       destination: read) { _ in }
        var preview = FavoritesSyncPreview(apple: apple, qobuz: qobuz)
        preview.recoverMappings(from: imported)
        var empty = FavoritesReadout()
        for kind in MediaKind.allCases { empty.collections[kind] = FavoriteCollection([], observed: 0) }
        preview.observe(apple: empty, qobuz: empty, at: .now)
        var source = empty
        source.collections[.track] = FavoriteCollection(
            [FavoriteItem(id: sourceID, catalogID: sourceID, label: track.label, media: track)], observed: 1)
        preview.observe(apple: source, qobuz: empty, at: .now)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = ImportStore(file: folder.appendingPathComponent("pilot.sqlite"))
        return (folder, store, preview, FavoriteWriteFixture(account: apple, ids: [sourceID]))
    }

    #if !SWIFT_PACKAGE
    @Test
    #endif
    func favoritesSyncRejectsAnotherAccountBeforeReading() async throws {
        let apple = AccountScope(provider: .apple, account: "apple", storefront: "de", connection: "fixture")
        let qobuz = AccountScope(provider: .qobuz, account: "qobuz", storefront: "de", connection: "fixture")
        let other = AccountScope(provider: .apple, account: "other", storefront: "de", connection: "fixture")
        let initial = FavoritesSyncPreview(apple: apple, qobuz: qobuz)
        do {
            _ = try await FavoritesSyncPreview.scan(initial,
                apple: FavoritesScopeFixture(account: other), qobuz: FavoritesScopeFixture(account: qobuz),
                favoriteSongsPlaylistID: nil)
            try check(false)
        } catch ImportProblem.changed {
            try check(initial.checkedAt == nil)
        }
    }

    #if !SWIFT_PACKAGE
    @Test
    #endif
    func favoritesSyncPreviewKeepsAlbumsSeparateAndReportsBothDirections() async throws {
        let apple = AccountScope(provider: .apple, account: "apple", storefront: "de", connection: "fixture")
        let qobuz = AccountScope(provider: .qobuz, account: "qobuz", storefront: "de", connection: "fixture")
        let savedAlbum = Media(kind: .album, title: "Saved album", artist: "Performer", upc: "123456789012")
        let track = Media(kind: .track, title: "Song", artist: "Performer", album: "Album", isrc: "DEAAA0600001")
        let artist = Media(kind: .artist, title: "Followed artist")
        func item(_ id: String, _ media: Media) -> FavoriteItem {
            FavoriteItem(id: id, catalogID: id, label: media.label, media: media)
        }
        let appleTrack = item("at", track)
        let qobuzTrack = item("track", track)
        let appleArtist = item("ar", artist)
        let qobuzArtist = item("album", artist)
        let qobuzAlbum = item("album", savedAlbum)
        func snapshot(_ items: [MediaKind: [FavoriteItem]]) -> FavoritesReadout {
            var read = FavoritesReadout()
            for kind in MediaKind.allCases {
                let favorites = items[kind, default: []]
                read.collections[kind] = FavoriteCollection(favorites, observed: favorites.count)
            }
            return read
        }
        var barcodePreview = FavoritesSyncPreview(apple: apple, qobuz: qobuz)
        var paddedAlbum = savedAlbum
        paddedAlbum.upc = "00123456789012"
        barcodePreview.observe(apple: snapshot([.album: [item("padded", paddedAlbum)]]),
                               qobuz: snapshot([.album: [qobuzAlbum]]), at: .now)
        try check(barcodePreview.changes.count == 2 && barcodePreview.changes.allSatisfy { $0.status == .present })
        var state = FavoritesSyncPreview(apple: apple, qobuz: qobuz)
        func group(_ kind: FullSourceKind, _ item: FavoriteItem) -> FullSourceGroup {
            var group = FullSourceGroup(id: kind.rawValue, name: kind.rawValue, kind: kind)
            group.items = [.init(sourceID: item.id, catalogID: item.catalogID, media: item.media, label: item.label)]
            return group
        }
        let reader = FullPreviewFixture(rateLimitFirst: false)
        var inventory = FullInventory()
        inventory.capturing = false
        inventory.groups = [group(.savedAlbums, item("aa", savedAlbum)), group(.favoriteArtists, appleArtist),
                            group(.favoriteSongs, appleTrack)]
        let full = try await FullImportPreview.scan(FullImportPreview(apple: apple, qobuz: qobuz, inventory: inventory),
                                                    destination: reader) { _ in }
        state.recoverMappings(from: full)
        var source = snapshot([.track: [appleTrack, appleTrack]])
        source.savedAlbums = 1
        var destination = snapshot([.album: [qobuzAlbum], .artist: [qobuzArtist]])
        state.observe(apple: source, qobuz: destination, at: .now)
        try check(state.changes.count == 3)
        try check(state.changes.allSatisfy(\.beforeBaseline))
        // Existing checkpoints have no observation date.
        state = try JSONDecoder().decode(FavoritesSyncPreview.self, from: JSONEncoder().encode(state))
        try check(state.changes.allSatisfy { $0.observedAt == nil })
        try check(state.changes.first { $0.kind == .album }?.status == .savedOnly)
        try check(state.changes.first { $0.source == .apple && $0.kind == .track }?.status == .proposed)
        try check(state.changes.first { $0.source == .qobuz && $0.kind == .artist }?.status == .proposed)
        destination.collections[.track] = FavoriteCollection([qobuzTrack], observed: 1)
        let observedAt = Date(timeIntervalSinceReferenceDate: 700_000_000)
        state.observe(apple: source, qobuz: destination, at: observedAt)
        try check(state.changes.first { $0.source == .qobuz && $0.kind == .track }?.beforeBaseline == false)
        try check(state.changes.first { $0.source == .qobuz && $0.kind == .track }?.status == .present)
        try check(state.changes.first { $0.source == .qobuz && $0.kind == .track }?.observedAt == observedAt)
        try check(state.changes.first { $0.kind == .artist }?.status == .proposed)
        source.collections[.track] = FavoriteCollection([], observed: 1, issue: "Favorite flag omitted")
        state.observe(apple: source, qobuz: destination, at: .now)
        try check(state.changes.first { $0.source == .qobuz && $0.kind == .track }?.observedAt == observedAt)
        try check(state.changes.contains { $0.removed } == false)
        source.collections[.track] = FavoriteCollection([], observed: 0)
        state.observe(apple: source, qobuz: destination, at: .now)
        try check(state.changes.first { $0.source == .apple && $0.kind == .track }?.status == .removal)
        try check(state.csv.contains("1 saved albums"))
    }

    #if !SWIFT_PACKAGE
    @Test
    #endif
    func favoritesPreviewWaitsThirtyMinutesAndHonorsProviderBackoff() throws {
        let first = Date(timeIntervalSince1970: 1000)
        try check(FavoritesPreviewSchedule.next(lastAttempt: nil, retryAt: nil, now: first) == first)
        try check(FavoritesPreviewSchedule.next(lastAttempt: first, retryAt: nil, now: first) ==
                  first.addingTimeInterval(1800))
        let retry = first.addingTimeInterval(2400)
        try check(FavoritesPreviewSchedule.next(lastAttempt: first, retryAt: retry, now: first) == retry)
        let woke = first.addingTimeInterval(3000)
        try check(FavoritesPreviewSchedule.next(lastAttempt: first, retryAt: nil, now: woke) <= woke)
    }

    #if !SWIFT_PACKAGE
    @Test
    #endif
    func favoritesDiagnosticsAttributeAuthorizationAndPartialReads() async throws {
        let apple = AccountScope(provider: .apple, account: "apple", storefront: "de", connection: "fixture")
        let qobuz = AccountScope(provider: .qobuz, account: "qobuz", storefront: "de", connection: "fixture")
        let initial = FavoritesSyncPreview(apple: apple, qobuz: qobuz)
        let authorization = FavoritesSyncDiagnostics()
        #if SWIFT_PACKAGE
        let tokenError: any Error = ImportProblem.response(500)
        #else
        let tokenError: any Error = AppleMusicTokenFailure(cause: ImportProblem.response(500))
        #endif

        do {
            _ = try await FavoritesSyncPreview.scan(initial,
                apple: FavoritesDiagnosticFixture(account: apple, authorizationError: tokenError),
                qobuz: FavoritesDiagnosticFixture(account: qobuz), favoriteSongsPlaylistID: nil,
                diagnostics: authorization)
            try check(false)
        } catch {
            let failure = try required(authorization.issues.first)
            try check(failure.provider == .apple && failure.operation == .authorization)
            try check(failure.message.contains("HTTP 500"))
        }

        let diagnostics = FavoritesSyncDiagnostics()
        let retry = Date.now.addingTimeInterval(3600)
        var partial = FavoritesReadout()
        for kind in MediaKind.allCases {
            partial.collections[kind] = FavoriteCollection([], observed: 0, issue: "Incomplete fixture")
        }
        var limited = partial
        limited.retryAt = retry
        let scanned = try await FavoritesSyncPreview.scan(initial,
            apple: FavoritesDiagnosticFixture(account: apple, readout: partial),
            qobuz: FavoritesDiagnosticFixture(account: qobuz, readout: limited),
            favoriteSongsPlaylistID: nil, diagnostics: diagnostics)
        try check(scanned.lastSuccessfulAt == nil && scanned.retryAt == retry)
        try check(diagnostics.issues.map(\.provider) == [.apple, .qobuz])
        try check(diagnostics.issues.allSatisfy { $0.operation == .favorites })
        try check(diagnostics.issues.last?.message.contains("HTTP 429") == true)
    }

    #if !SWIFT_PACKAGE
    @Test
    #endif
    func favoritesDiagnosticsReportReadbackWithoutReplayingWrites() async throws {
        let fixture = try await favoritesPilotFixture()
        defer { try? FileManager.default.removeItem(at: fixture.folder) }
        let runner = FavoritesSyncRunner(store: fixture.store, readbackDelays: [.zero])
        let draft = try required(fixture.preview.pilotDraft(source: .apple, journal: FavoritesWriteJournal()))
        let interrupted = FavoriteWriteFixture(account: fixture.preview.qobuz, failure: .lostBeforeAdd)
        let journal = try await runner.apply(draft, selecting: Set(draft.items.map(\.id)), current: fixture.preview,
                                             apple: fixture.apple, qobuz: interrupted, favoriteSongsPlaylistID: nil)
        try check(journal.pendingReadbacks.count == 1)
        let unavailable = FavoriteWriteFixture(account: fixture.preview.qobuz, failure: .outage)
        let diagnostics = FavoritesSyncDiagnostics()
        let stillPending = try await runner.reconcile(current: fixture.preview, apple: fixture.apple,
            qobuz: unavailable, favoriteSongsPlaylistID: nil, diagnostics: diagnostics)
        let issue = try required(diagnostics.issues.first)
        try check(issue.provider == .qobuz && issue.operation == .readback && issue.message.contains("503"))
        try check(stillPending.pendingReadbacks.count == 1)
        let writes = await unavailable.writes
        try check(writes.isEmpty)
    }

    #if !SWIFT_PACKAGE
    @Test
    #endif
    func favoritesDiagnosticsPersistRetryAndRecoveryForTheAccountPair() async throws {
        let fixture = try await favoritesPilotFixture()
        defer { try? FileManager.default.removeItem(at: fixture.folder) }
        let pair = fixture.preview.accountPair
        let diagnostics = FavoritesSyncDiagnostics()
        let first = Date(timeIntervalSince1970: 1000)
        let opaqueError = NSError(domain: "Fixture", code: 9,
                                  userInfo: [NSLocalizedDescriptionKey: "X-User-Auth-Token=secret-123"])
        #if SWIFT_PACKAGE
        let tokenError: any Error = opaqueError
        #else
        let tokenError: any Error = AppleMusicTokenFailure(cause: opaqueError)
        #endif
        try fixture.store.saveFavoritesSyncPreview(fixture.preview)
        try check(try fixture.store.favoritesSyncFailure(pair) == nil)
        try check(try fixture.store.favoritesSyncPreview()?.accountPair == pair)
        diagnostics.record(tokenError, provider: .apple, operation: .authorization)
        let failure = try required(diagnostics.updatedFailure(previous: nil, attemptedAt: first, completedAt: nil))
        let payload = try JSONEncoder().encode(failure)
        try check(!String(decoding: payload, as: UTF8.self).contains("secret-123"))
        try fixture.store.saveFavoritesSyncFailure(failure, pair: pair)

        let relaunched = ImportStore(file: fixture.folder.appendingPathComponent("pilot.sqlite"))
        let saved = try required(relaunched.favoritesSyncFailure(pair))
        let otherApple = AccountScope(provider: .apple, account: "other", storefront: "de", connection: "fixture")
        let other = FavoritesSyncPreview(apple: otherApple, qobuz: pair.qobuz).accountPair
        try check(try relaunched.favoritesSyncFailure(other) == nil)
        try check(saved.retry(isChecking: false, isPaused: false, nextCheck: nil) == .needsConnection)
        try check(saved.retry(isChecking: true, isPaused: false, nextCheck: nil) == .inProgress)
        try check(saved.retry(isChecking: false, isPaused: true, nextCheck: nil) == .paused)
        let normal = FavoritesPreviewSchedule.next(lastAttempt: first, retryAt: nil, now: first)
        try check(saved.retry(isChecking: false, isPaused: false, nextCheck: normal) == .scheduled(first.addingTimeInterval(1800)))
        let backedOff = first.addingTimeInterval(3600)
        let next = FavoritesPreviewSchedule.next(lastAttempt: first, retryAt: backedOff, now: first)
        try check(saved.retry(isChecking: false, isPaused: false, nextCheck: next) == .scheduled(backedOff))

        let canceled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try diagnostics.updatedFailure(previous: saved, attemptedAt: next, completedAt: next)
        }
        do {
            _ = try await canceled.value
            try check(false)
        } catch is CancellationError {
            try check(try relaunched.favoritesSyncFailure(pair)?.recoveredAt == nil)
        }

        let recovered = try required(FavoritesSyncDiagnostics().updatedFailure(
            previous: saved, attemptedAt: next, completedAt: next
        ))
        try relaunched.saveFavoritesSyncFailure(recovered, pair: pair)
        let afterRecovery = try required(fixture.store.favoritesSyncFailure(pair))
        try check(afterRecovery.issues == saved.issues && afterRecovery.attemptedAt == first)
        try check(afterRecovery.retry(isChecking: false, isPaused: false, nextCheck: nil) == .recovered(next))
    }

    #if !SWIFT_PACKAGE
    @Test
    #endif
    func sameISRCReviewRequiresReleaseEvidence() async throws {
        let reader = ReleaseReviewFixture()
        var group = FullSourceGroup(id: "playlist", name: "Review samples", kind: .playlist)
        group.items = ["UPC", "Punctuation", "Conflict", "Duplicate"].enumerated().map { index, title in
            let media = Media(kind: .track, title: title, artist: "Performer",
                              album: "Album: Edition", isrc: "DEAAA0600001", duration: 120)
            return FullSourceItem(sourceID: "apple-\(index)", catalogID: String(100 + index), media: media,
                                  label: media.label)
        }
        var inventory = FullInventory()
        inventory.groups = [group]
        inventory.capturing = false
        let apple = AccountScope(provider: .apple, account: "apple", storefront: "de", connection: "fixture")
        let initial = FullImportPreview(apple: apple, qobuz: try await reader.scope(), inventory: inventory)
        var preview = try await FullImportPreview.scan(initial, destination: reader) { _ in }
        try check(preview.unresolvedReleaseQueries.count == 4)
        preview.resolvePlaylistReleases(
            appleBarcodes: ["100": "0197186110003", "102": "0197186110003", "103": "0197186110003"],
            qobuzBarcodes: [
                "UPC-1": "197186110003", "UPC-2": "5060243324480", "Conflict-1": "5060243324480",
                "Duplicate-1": "197186110003", "Duplicate-2": "0197186110003"
            ]
        )
        try check(preview.rows(in: group).map { $0.selected?.id } == ["UPC-1", "Punctuation-1", nil, nil])
        try check(preview.playlistReleaseReview?.verifiedByBarcode == 1)
        try check(preview.playlistReleaseReview?.verifiedByMetadata == 1)
        try check(preview.csv.contains("Same ISRC and release barcode"))
    }

    #if !SWIFT_PACKAGE
    @Test
    #endif
    func playlistISRCEnrichmentReusesCatalogQueriesAndPreservesOrder() async throws {
        let isrc = "DEAAA0600001"
        let reader = FullPreviewFixture(rateLimitFirst: false, trackISRC: isrc)
        let track = Media(kind: .track, title: "Track", artist: "Artist")
        let item = FullSourceItem(sourceID: "i.fixture", media: track, label: track.label)
        var group = FullSourceGroup(id: "playlist", name: "New listing", kind: .playlist)
        group.items = [item, item]
        var inventory = FullInventory()
        inventory.groups = [group]
        inventory.capturing = false
        let apple = AccountScope(provider: .apple, account: "apple", storefront: "de", connection: "fixture")
        let initial = FullImportPreview(apple: apple, qobuz: try await reader.scope(), inventory: inventory)
        var preview = try await FullImportPreview.scan(initial, destination: reader) { _ in }
        try check(preview.playlistMatches == 0)
        var metadata = ApplePlaylistISRCs()
        metadata.libraryToCatalog["i.fixture"] = "1234"
        metadata.codes["1234"] = isrc
        preview.addPlaylistISRCs(metadata)
        let result = try await FullImportPreview.scan(preview, destination: reader) { _ in }
        try check(result.playlistISRCReport?.matchedAfter == 2)
        let enriched = try required(result.inventory.groups.first)
        try check(result.rows(in: enriched).map(\.position) == [1, 2])
        try check(result.rows(in: enriched).map(\.status) == [.proposed, .proposed])
        try check(result.csv.contains(isrc))
        let requests = await reader.lookups
        try check(requests == 1)
    }

    #if !SWIFT_PACKAGE
    @Test
    #endif
    func fullPreviewReadsAllPagesAndRetainsRepeatedOccurrences() async throws {
        let first = try required(URL(string: "https://api.music.apple.com/v1/me/library/playlists/p.fixture/tracks"))
        let second = try required(URL(string: "\(first.absoluteString)?offset=2"))
        let resolved = try FullPreviewPaging.preservingQuery(
            ["limit": "25", "extend": "inFavorites", "filter[inFavorites]": "true"], in: second
        )
        let query = try required(URLComponents(url: resolved, resolvingAgainstBaseURL: false)?.queryItems)
        try check(query.contains(URLQueryItem(name: "offset", value: "2")))
        try check(query.contains(URLQueryItem(name: "extend", value: "inFavorites")))
        try check(query.contains(URLQueryItem(name: "filter[inFavorites]", value: "true")))
        var saved: [String] = []
        let read = try await FullPreviewPaging.read(from: first, fetch: { url in
            if url == first { return FullPreviewPage(items: ["one", "two"], next: second, total: 3) }
            return FullPreviewPage(items: ["one"], next: nil, total: 3)
        }, checkpoint: { saved = $0; try check($1 == 3) })
        try check(read == ["one", "two", "one"])
        try check(saved == read)
        do {
            _ = try await FullPreviewPaging.read(from: first, fetch: { _ in
                FullPreviewPage(items: ["one"], next: first, total: 3)
            }, checkpoint: { saved = $0; try check($1 == 3) })
            try check(false)
        } catch ImportProblem.incomplete {
            try check(saved == ["one"])
        }
        do {
            _ = try await FullPreviewPaging.read(from: first, fetch: { url in
                guard url == first else { throw ImportProblem.unauthorized }
                return FullPreviewPage(items: ["one", "two"], next: second, total: 3)
            }, checkpoint: { saved = $0; try check($1 == 3) })
            try check(false)
        } catch ImportProblem.unauthorized {
            try check(saved == ["one", "two"])
        }
    }

    #if !SWIFT_PACKAGE
    @Test
    #endif
    func fullPreviewChecksOrderedPlaylistsAndDeduplicatesFavoriteProposals() async throws {
        let reader = FullPreviewFixture()
        let track = Media(kind: .track, title: "Track", artist: "Artist", isrc: "DEAAA0600001")
        let album = Media(kind: .album, title: "Album", artist: "Artist", upc: "012345678901")
        let trackSource = FullSourceItem(sourceID: "apple-track", media: track, label: track.label)
        let albumSource = FullSourceItem(sourceID: "apple-album", media: album, label: album.label)
        var same = FullSourceGroup(id: "same", name: "Same", kind: .playlist)
        same.items = [trackSource, trackSource]
        var collision = FullSourceGroup(id: "collision", name: "Collision", kind: .playlist)
        collision.items = [trackSource]
        var saved = FullSourceGroup(id: "saved", name: "Saved albums", kind: .savedAlbums)
        saved.items = [albumSource]
        var favorite = FullSourceGroup(id: "favorite", name: "Favorite albums", kind: .favoriteAlbums)
        favorite.items = [albumSource]
        favorite.issue = "A favorite flag is unavailable."
        let empty = FullSourceGroup(id: "empty", name: "Empty", kind: .playlist)
        var unreadable = FullSourceGroup(id: "unreadable", name: "Unreadable", kind: .playlist)
        unreadable.issue = "The source playlist could not be read."
        var songs = FullSourceGroup(id: "songs", name: "Favorite songs", kind: .favoriteSongs)
        songs.issue = "The system Favorite Songs playlist could not be verified in full."
        var inventory = FullInventory()
        inventory.groups = [same, collision, saved, favorite, empty, unreadable, songs]
        inventory.capturing = false
        let apple = AccountScope(provider: .apple, account: "apple", storefront: "de", connection: "fixture")
        let initial = FullImportPreview(apple: apple, qobuz: try await reader.scope(), inventory: inventory)
        let limited = try await FullImportPreview.scan(initial, destination: reader, concurrentReads: 1) { _ in }
        try check(!limited.matched && limited.retryAfter != nil)
        try check(limited.rows(in: same).allSatisfy { $0.status == .deferred })
        var resumed = limited
        resumed.retryAfter = .distantPast
        let result = try await FullImportPreview.scan(resumed, destination: reader, concurrentReads: 1) { _ in }
        try check(result.verifiedDestination && result.matched)
        try check(result.rows(in: same).map(\.status) == [.existing, .existing])
        try check(result.rows(in: same).map(\.position) == [1, 2])
        try check(result.playlistStatus(for: collision).status == .review)
        try check(result.playlistStatus(for: empty).status == .proposed)
        try check(result.playlistStatus(for: unreadable).status == .deferred)
        try check(result.inventory.incomplete && result.csv.contains("A favorite flag is unavailable."))
        try check(result.proposedFavorites == 1)
        try check(result.csv.contains("Favorite albums, Saved albums"))
        try check(result.counts.values.reduce(0, +) == 5)
        let calls = await reader.lookups
        try check(calls == 3)
        var reconciled = result
        try reconciled.inventory.reconcileFavoriteSongs(playlistID: same.id)
        let reconciledSongs = try required(reconciled.inventory.groups.first { $0.id == songs.id })
        try check(reconciledSongs.issue == nil)
        try check(reconciled.rows(in: reconciledSongs).map(\.status) == [.proposed])
        try check(reconciled.proposedFavorites == 2)
        let changed = FullImportPreview(apple: apple, qobuz: apple, inventory: inventory)
        do {
            _ = try await FullImportPreview.scan(changed, destination: reader) { _ in }
            try check(false)
        } catch ImportProblem.changed {
            let calls = await reader.lookups
            try check(calls == 3)
        }
    }

    #if !SWIFT_PACKAGE
    @Test
    #endif
    func qobuzCompletionIsExactOneTimeAndExpires() throws {
        let now = ContinuousClock.now
        let expected = try required(QobuzCompletion(scheme: "bet.kalam.musicimport.local", now: now))
        var pending: QobuzCompletion? = expected
        let wrong = try required(QobuzCompletion(scheme: "bet.kalam.musicimport.local", now: now))
        let otherApp = try required(QobuzCompletion(scheme: "bet.kalam.musicimport", now: now))
        let components = try required(URLComponents(url: expected.url, resolvingAgainstBaseURL: false))
        try check(components.queryItems?.map(\.name) == ["state"])
        try check(!QobuzCompletion.consume(wrong.url, pending: &pending, now: now))
        try check(!QobuzCompletion.consume(otherApp.url, pending: &pending, now: now))
        try check(!QobuzCompletion.consume(expected.url, pending: &pending, now: now.advanced(by: .seconds(30))))
        try check(QobuzCompletion.consume(expected.url, pending: &pending, now: now))
        try check(!QobuzCompletion.consume(expected.url, pending: &pending, now: now))
    }

    #if !SWIFT_PACKAGE
    @Test
    #endif
    func appleCSVHandoffPreservesOrderAndQuotedMetadata() throws {
        let song = Media(kind: .track, title: #"Track "One""#, artist: "Artist, The", album: "Album")
        let collection = SourceCollection(title: "Playlist", origin: "Apple Music", kind: .playlist,
                                          items: [song, song], fingerprint: "playlist")
        let csv = String(decoding: SoundiizExport.data(for: collection), as: UTF8.self)
        try check(csv == "\"title\",\"artist\",\"album\",\"isrc\"\r\n" +
                  "\"Track \"\"One\"\"\",\"Artist, The\",\"Album\",\"\"\r\n" +
                  "\"Track \"\"One\"\"\",\"Artist, The\",\"Album\",\"\"\r\n")
    }

    #if !SWIFT_PACKAGE
    @Test
    #endif
    func fixturePilotImportsAppleSelectionsAndRepeatsWithoutWrites() async throws {
        let fixture = try Fixture()
        let preview = try await ImportPlanner.preview(collections: fixture.sources, destination: fixture.qobuz)
        let albums = preview.rows.filter { $0.source.kind == .album && $0.state == .ready }
        try check(albums.contains { $0.scope.provider == .qobuz && $0.selection?.id == "qobuz-album" })
        try check(preview.rows.contains { $0.state == .alreadyPresent && $0.source.title == "Loose" })
        try check(preview.rows.contains { $0.state == .review && $0.source.title == "Remaster" && !$0.included })
        try check(preview.rows.contains { $0.state == .unavailable && $0.source.title == "Unavailable" })
        let batch = try ImportPlanner.approve(rows: preview.rows, collections: fixture.sources)
        try check(batch.actionCount == 7)
        let runner = ImportRunner(store: fixture.store, readbackDelays: [.zero])
        try await runner.install(batch)
        let result = try await runner.run(destination: fixture.qobuz)
        try check(result.complete)
        try check(result.operations.allSatisfy { $0.status == .verified })
        try check(try await fixture.qobuz.savedIDs(kind: .album) == ["qobuz-album"])
        try check(try await fixture.qobuz.savedIDs(kind: .track) == ["qobuz-loose", "qobuz-taste", "qobuz-only"])
        try check(try await fixture.qobuz.savedIDs(kind: .artist) == ["qobuz-artist"])
        let playlistID = try required(result.operations.last?.playlistID)
        try check(try await fixture.qobuz.playlistTracks(id: playlistID) == ["qobuz-taste", "qobuz-loose", "qobuz-taste"])

        let repeated = try await ImportPlanner.preview(collections: fixture.sources, destination: fixture.qobuz)
        let repeatBatch = try ImportPlanner.approve(rows: repeated.rows, collections: fixture.sources)
        try await runner.install(repeatBatch)
        let repeatResult = try await runner.run(destination: fixture.qobuz)
        try check(repeatResult.complete)
        try check(repeatResult.operations.allSatisfy { $0.status == .alreadyPresent })
        try check(await fixture.qobuz.createCalls == 1)
        try check(await fixture.qobuz.appendCalls == 1)
    }

    #if !SWIFT_PACKAGE
    @Test
    #endif
    func interruptedCreateAndAppendAreReadBackBeforeAnyRetry() async throws {
        let fixture = try Fixture()
        await fixture.qobuz.interrupt(create: true, append: true)
        let preview = try await ImportPlanner.preview(collections: fixture.sources, destination: fixture.qobuz)
        let batch = try ImportPlanner.approve(rows: preview.rows.filter { $0.playlist != nil }, collections: fixture.sources)
        let first = ImportRunner(store: fixture.store, readbackDelays: [.zero])
        try await first.install(batch)
        let created = try await first.run(destination: fixture.qobuz)
        try check(created.operations.first?.status == .creating)

        let reopened = ImportRunner(store: fixture.store, readbackDelays: [.zero])
        let reconciled = try await reopened.run(destination: fixture.qobuz, reconcileOnly: true)
        try check(reconciled.operations.first?.status == .readyToAppend)
        try check(await fixture.qobuz.appendCalls == 0)
        let appended = try await reopened.run(destination: fixture.qobuz)
        try check(appended.operations.first?.status == .appending)

        let final = try await ImportRunner(store: fixture.store, readbackDelays: [.zero])
            .run(destination: fixture.qobuz, reconcileOnly: true)
        try check(final.complete)
        try check(await fixture.qobuz.createCalls == 1)
        try check(await fixture.qobuz.appendCalls == 1)
    }

    #if !SWIFT_PACKAGE
    @Test
    #endif
    func acceptedSaveWithoutReadbackStaysPendingAndAccountChangeBlocksWrites() async throws {
        let fixture = try Fixture()
        await fixture.qobuz.ignoreAdds()
        let preview = try await ImportPlanner.preview(collections: fixture.sources, destination: fixture.qobuz)
        let batch = try ImportPlanner.approve(rows: preview.rows.filter { $0.source.kind == .album }, collections: fixture.sources)
        let runner = ImportRunner(store: fixture.store, readbackDelays: [.zero])
        try await runner.install(batch)
        let result = try await runner.run(destination: fixture.qobuz)
        try check(result.operations.first?.status == .saving)
        try check(!result.complete)

        await fixture.qobuz.changeAccount()
        let reopened = ImportRunner(store: fixture.store, readbackDelays: [.zero])
        let second = try await reopened.run(destination: fixture.qobuz)
        try check(second.operations.first?.status == .saving)
        try check(second.note?.contains("destination changed") == true)
        try check(await fixture.qobuz.saveCalls == 1)
    }

    #if !SWIFT_PACKAGE
    @Test
    #endif
    func partialDestinationReadDoesNotBecomeAnAddition() async throws {
        let fixture = try Fixture()
        await fixture.qobuz.breakSavedReads()
        let preview = try await ImportPlanner.preview(collections: fixture.sources, destination: fixture.qobuz)
        try check(preview.rows.allSatisfy { $0.playlist != nil })
        try check(preview.notices.contains { $0.contains("Qobuz could not verify existing albums") })
        try check(preview.rows.contains { $0.included })
    }
}

private struct Fixture {
    let store: ImportStore
    let qobuz: MockDestination
    let sources: [SourceCollection]

    init() throws {
        let album = Media(kind: .album, title: "Record", artist: "Group", upc: "123456789012")
        let loose = Media(kind: .track, title: "Loose", artist: "Group", isrc: "A00000000003")
        let taste = Media(kind: .track, title: "Taste", artist: "Group", isrc: "A00000000004")
        let artist = Media(kind: .artist, title: "Group")
        let remaster = Media(kind: .track, title: "Remaster", artist: "Group", isrc: "A00000000005")
        let alternate = Media(kind: .track, title: "Remaster (Live)", artist: "Group", isrc: "A00000000005")
        let unavailable = Media(kind: .track, title: "Unavailable", artist: "Group")

        qobuz = MockDestination(catalog: [
            item("qobuz-album", album), item("qobuz-loose", loose), item("qobuz-taste", taste),
            item("qobuz-artist", artist), item("qobuz-alternate", alternate)
        ], stored: [.track: ["qobuz-loose", "qobuz-only"]])
        sources = [
            SourceCollection(title: "Saved albums", origin: "Apple Music", kind: .savedAlbums,
                             items: [album], fingerprint: "albums"),
            SourceCollection(title: "Taste", origin: "Apple Music", kind: .favoriteTracks, items: [taste], fingerprint: "a"),
            SourceCollection(title: "Another Apple selection", origin: "Apple Music", kind: .favoriteTracks,
                             items: [taste, loose, remaster, unavailable], fingerprint: "favorites"),
            SourceCollection(title: "Artists", origin: "Apple Music", kind: .followedArtists, items: [artist], fingerprint: "f"),
            SourceCollection(title: "Three tracks", origin: "Apple Music", kind: .playlist,
                             items: [taste, loose, taste], fingerprint: "p")
        ]
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("music-import-test-\(UUID())")
        store = ImportStore(file: dir.appendingPathComponent("state.sqlite"))

        func item(_ id: String, _ media: Media) -> CatalogItem { CatalogItem(id: id, media: media) }
    }
}

private actor MockDestination: ImportDestination {
    let catalog: [CatalogItem]
    var stored: [MediaKind: Set<String>]
    var owned: [RemotePlaylist] = []
    var entries: [String: [String]] = [:]
    var saveCalls = 0
    var createCalls = 0
    var appendCalls = 0
    var lostCreate = false
    var lostAppend = false
    var ignore = false
    var incomplete = false
    var account = "test"

    init(catalog: [CatalogItem], stored: [MediaKind: Set<String>]) {
        self.catalog = catalog
        self.stored = stored
    }

    func scope() async throws -> AccountScope {
        AccountScope(provider: .qobuz, account: account, storefront: "de", connection: "fixture")
    }

    func candidates(for media: Media) async throws -> [CatalogItem] {
        catalog.filter {
            $0.media.kind == media.kind && ($0.media.title == media.title ||
                (media.isrc != nil && $0.media.isrc == media.isrc))
        }
    }

    func savedIDs(kind: MediaKind) async throws -> Set<String> {
        if incomplete { throw ImportProblem.incomplete }
        return stored[kind, default: []]
    }

    func save(_ item: CatalogItem) async throws {
        saveCalls += 1
        if !ignore { stored[item.media.kind, default: []].insert(item.id) }
    }

    func playlists() async throws -> [RemotePlaylist] { owned }

    func playlistTracks(id: String) async throws -> [String] {
        guard let tracks = entries[id] else { throw ImportProblem.incomplete }
        return tracks
    }

    func createPlaylist(name: String, marker: String) async throws {
        createCalls += 1
        let id = String(createCalls)
        owned.append(RemotePlaylist(id: id, name: name, marker: marker))
        entries[id] = []
        if lostCreate {
            lostCreate = false
            throw ImportProblem.pending
        }
    }

    func appendTracks(_ ids: [String], to playlist: String) async throws {
        appendCalls += 1
        entries[playlist, default: []] += ids
        if lostAppend {
            lostAppend = false
            throw ImportProblem.pending
        }
    }

    func interrupt(create: Bool, append: Bool) { lostCreate = create; lostAppend = append }
    func ignoreAdds() { ignore = true }
    func breakSavedReads() { incomplete = true }
    func changeAccount() { account = "changed" }
}

private struct CheckFailure: LocalizedError {
    let line: UInt
    var errorDescription: String? { "Fixture check failed at PilotTests.swift:\(line)." }
}

private func check(_ condition: Bool, line: UInt = #line) throws {
    if !condition { throw CheckFailure(line: line) }
}

private func required<T>(_ value: T?, line: UInt = #line) throws -> T {
    guard let value else { throw CheckFailure(line: line) }
    return value
}

private actor FullPreviewFixture: QobuzPreviewReading {
    private(set) var lookups = 0
    let rateLimitFirst: Bool
    let trackISRC: String?
    let trackID: String

    init(rateLimitFirst: Bool = true, trackISRC: String? = nil, trackID: String = "track") {
        self.rateLimitFirst = rateLimitFirst
        self.trackISRC = trackISRC
        self.trackID = trackID
    }

    func scope() async throws -> AccountScope {
        AccountScope(provider: .qobuz, account: "qobuz", storefront: "de", connection: "fixture")
    }

    func candidates(for media: Media) async throws -> [CatalogItem] {
        lookups += 1
        if rateLimitFirst && lookups == 1 { throw ImportProblem.rateLimited(1) }
        var result = media
        if media.kind == .track, let trackISRC { result.isrc = trackISRC }
        return [CatalogItem(id: media.kind == .track ? trackID : "album", media: result)]
    }

    func savedIDs(kind: MediaKind) async throws -> Set<String> { [] }

    func playlists() async throws -> [RemotePlaylist] {
        [RemotePlaylist(id: "q-same", name: "Same", marker: nil),
         RemotePlaylist(id: "q-collision", name: "Collision", marker: nil)]
    }

    func playlistTracks(id: String) async throws -> [String] {
        id == "q-same" ? ["track", "track"] : ["different"]
    }
}

private struct ReleaseReviewFixture: QobuzPreviewReading {
    func scope() async throws -> AccountScope {
        AccountScope(provider: .qobuz, account: "qobuz", storefront: "de", connection: "fixture")
    }

    func candidates(for media: Media) async throws -> [CatalogItem] {
        var alternate = media
        alternate.album = "Album — Edition"
        let first = CatalogItem(id: "\(media.title)-1", media: alternate)
        if media.title == "Duplicate" || media.title == "UPC" {
            return [first, CatalogItem(id: "\(media.title)-2", media: alternate)]
        }
        return [first]
    }

    func savedIDs(kind: MediaKind) async throws -> Set<String> { [] }
    func playlists() async throws -> [RemotePlaylist] { [] }
    func playlistTracks(id: String) async throws -> [String] { [] }
}

private struct FavoritesScopeFixture: AppleFavoritesReading, QobuzFavoritesReading {
    let account: AccountScope
    func scope() async throws -> AccountScope { account }
    func explicitFavorites(favoriteSongsPlaylistID: String?) async throws -> FavoritesReadout {
        throw ImportProblem.message("Unexpected account read")
    }
    func explicitFavorites(previous: FavoritesReadout?) async throws -> FavoritesReadout {
        throw ImportProblem.message("Unexpected account read")
    }
    func candidates(for media: Media) async throws -> [CatalogItem] {
        throw ImportProblem.message("Unexpected catalog read")
    }
    func favoriteCandidates(for media: Media, storefront: String) async throws -> [CatalogItem] {
        throw ImportProblem.message("Unexpected catalog read")
    }
}

private struct FavoritesDiagnosticFixture: AppleFavoritesReading, QobuzFavoritesReading {
    let account: AccountScope
    var authorizationError: (any Error)? = nil
    var readout = FavoritesReadout()

    func scope() async throws -> AccountScope {
        if let authorizationError { throw authorizationError }
        return account
    }

    func explicitFavorites(favoriteSongsPlaylistID: String?) async throws -> FavoritesReadout { readout }
    func explicitFavorites(previous: FavoritesReadout?) async throws -> FavoritesReadout { readout }
    func candidates(for media: Media) async throws -> [CatalogItem] { [] }
    func favoriteCandidates(for media: Media, storefront: String) async throws -> [CatalogItem] { [] }
}

private actor FavoriteWriteFixture: FavoriteAdditionEndpoint {
    enum Failure { case none, lostBeforeAdd, lostAfterAdd, unknown, rateLimit, expired, outage }
    let account: AccountScope
    var ids: Set<String>
    let failure: Failure
    let store: ImportStore?
    let pair: FavoriteAccountPair?
    private(set) var writes: [String] = []
    private var pauseOnWrite = false

    init(account: AccountScope, ids: Set<String> = [], failure: Failure = .none,
         store: ImportStore? = nil, pair: FavoriteAccountPair? = nil) {
        self.account = account
        self.ids = ids
        self.failure = failure
        self.store = store
        self.pair = pair
    }

    func scope() async throws -> AccountScope {
        if failure == .expired { throw ImportProblem.unauthorized }
        return account
    }

    func favoriteMembership(id: String, kind: MediaKind, favoriteSongsPlaylistID: String?) async throws -> Bool? {
        if failure == .outage { throw ImportProblem.response(503) }
        return failure == .unknown ? nil : ids.contains(id)
    }

    func pauseAfterNextWrite() { pauseOnWrite = true }

    func addFavorite(id: String, kind: MediaKind) async throws {
        if let store, let pair {
            let journal = try store.favoritesWriteJournal(pair)
            try check(journal.records.contains { $0.addition.targetID == id && $0.status == .awaitingReadback })
        }
        writes.append(id)
        if failure == .rateLimit { throw ImportProblem.rateLimited(90) }
        if failure == .lostBeforeAdd { throw ImportProblem.pending }
        ids.insert(id)
        if pauseOnWrite, let store, let pair {
            pauseOnWrite = false
            let paused = try store.favoritesWritePolicy(pair).pausing()
            try store.saveFavoritesWritePolicy(paused, pair: pair)
        }
        if failure == .lostAfterAdd { throw ImportProblem.pending }
    }
}

#if SWIFT_PACKAGE
@main
struct FixturePilot {
    static func main() async throws {
        let suite = PilotTests()
        try suite.qobuzCompletionIsExactOneTimeAndExpires()
        try suite.appleCSVHandoffPreservesOrderAndQuotedMetadata()
        try await suite.fixturePilotImportsAppleSelectionsAndRepeatsWithoutWrites()
        try await suite.interruptedCreateAndAppendAreReadBackBeforeAnyRetry()
        try await suite.acceptedSaveWithoutReadbackStaysPendingAndAccountChangeBlocksWrites()
        try await suite.partialDestinationReadDoesNotBecomeAnAddition()
        try await suite.fullPreviewReadsAllPagesAndRetainsRepeatedOccurrences()
        try await suite.fullPreviewChecksOrderedPlaylistsAndDeduplicatesFavoriteProposals()
        try await suite.playlistISRCEnrichmentReusesCatalogQueriesAndPreservesOrder()
        try await suite.sameISRCReviewRequiresReleaseEvidence()
        try await suite.favoritesSyncPreviewKeepsAlbumsSeparateAndReportsBothDirections()
        try suite.favoritesPreviewWaitsThirtyMinutesAndHonorsProviderBackoff()
        try await suite.favoritesSyncRejectsAnotherAccountBeforeReading()
        try await suite.favoritesRunnerJournalsThenReadsBackWithoutReplay()
        try await suite.uncertainWriteStaysHeldUntilReviewedAndCannotReplay()
        try await suite.favoritesRunnerHoldsRemovedAndUnknownFavoritesAndSkipsExisting()
        try await suite.favoritesRunnerRequiresPilotAndFreshPreviewBeforeUsingScheduledWrites()
        try suite.legacyFavoriteSongsReferenceIsAccountScoped()
        try await suite.favoritesDiagnosticsAttributeAuthorizationAndPartialReads()
        try await suite.favoritesDiagnosticsReportReadbackWithoutReplayingWrites()
        try await suite.favoritesDiagnosticsPersistRetryAndRecoveryForTheAccountPair()
        print("Fixture checks: 21 passed. No live accounts were used.")
    }
}
#endif
