import AppKit
import Combine
import Foundation
import Observation
import OSLog
import ServiceManagement
#if SWIFT_PACKAGE
import MusicImportCore
#endif

@MainActor @Observable
final class ImportModel {
    private(set) var favoritesSnapshot: FavoritesSyncPreview?
    private(set) var favoritesWriteJournal = FavoritesWriteJournal()
    private(set) var favoritesWritePolicy = FavoritesWritePolicy()
    private(set) var favoritesLastAttempt = UserDefaults.standard.object(forKey: "favoritesLastAttempt") as? Date
    private var lastFavoritesFailure: FavoritesSyncFailure?
    private(set) var checkingFavorites = false
    private(set) var favoritesAuthorizationFailed = false
    private(set) var appleScope: AccountScope?
    private(set) var qobuzScope: AccountScope?
    private(set) var connectingQobuz = false
    private(set) var busy = false
    private(set) var notice: String?
    private(set) var error: String?
    private(set) var loginStatus: String = ""
    private(set) var launchAtLogin = false

    private enum SyncRun { case apply, resume, readback }

    private let apple = AppleMusicClient()
    private var qobuz: QobuzClient?
    private var store: ImportStore?
    private var favoritesRunner: FavoritesSyncRunner?
    private var favoriteSongsPlaylistID: String?
    private var favoritesScheduleEnabled = UserDefaults.standard.bool(forKey: "favoritesPreviewEnabled")
    private var favoritesConnectionIssue: String?
    private var loaded = false
    private var task: Task<Void, Never>?
    private var qobuzCompletion: QobuzCompletion?
    private var favoritesTimer: Task<Void, Never>?
    @ObservationIgnored private var favoritesWake: AnyCancellable?

    var isSyncPaused: Bool { !favoritesScheduleEnabled || favoritesWritePolicy.lanes.isEmpty }

    var favoritesNextCheck: Date? {
        guard !isSyncPaused, qobuzScope != nil else { return nil }
        return FavoritesPreviewSchedule.next(lastAttempt: favoritesLastAttempt, retryAt: favoritesRetryAt, now: .now)
    }

    var favoritesRetryUntil: Date? {
        favoritesRetryAt.flatMap { $0 > .now ? $0 : nil }
    }

    var favoritesFailure: FavoritesSyncFailure? {
        guard let snapshot = favoritesSnapshot,
              appleScope == nil || snapshot.apple == appleScope,
              qobuzScope == nil || snapshot.qobuz == qobuzScope else { return nil }
        return lastFavoritesFailure
    }

    var favoritesHealthProblem: String? {
        if let favoritesConnectionIssue { return favoritesConnectionIssue }
        guard loaded, !busy else { return nil }
        if qobuzScope == nil || appleScope == nil { return "Check your connections in Accounts." }
        guard let snapshot = favoritesSnapshot,
              snapshot.apple == appleScope, snapshot.qobuz == qobuzScope else {
            return "Connect the accounts approved for this sync."
        }
        if let attempt = favoritesLastAttempt, snapshot.lastSuccessfulAt.map({ $0 < attempt }) != false {
            return "The last check did not complete."
        }
        return nil
    }

    var syncStatus: String {
        if checkingFavorites { return "Checking both accounts…" }
        if favoritesHealthProblem != nil || favoritesRetryUntil != nil || !favoritesWriteJournal.pendingReadbacks.isEmpty {
            return "Sync needs attention"
        }
        return isSyncPaused ? "Sync paused" : "Sync active"
    }

    var canSyncNow: Bool { !isSyncPaused && canCheckFavorites }

    var canPauseSync: Bool { !isSyncPaused && favoritesSnapshot != nil }

    var canResumeSync: Bool {
        isSyncPaused && canCheckFavorites && !favoritesWriteJournal.verifiedLanes.isEmpty
    }

    var canRecheckReadback: Bool {
        canCheckFavorites && !favoritesWriteJournal.pendingReadbacks.isEmpty
    }

    private var canCheckFavorites: Bool {
        !busy && qobuzScope != nil && favoritesSnapshot != nil && favoritesRetryUntil == nil
    }

    private var favoritesRetryAt: Date? {
        [favoritesSnapshot?.retryAt, favoritesWriteJournal.retryAt].compactMap { $0 }.max()
    }

    func restore() {
        guard !loaded else { return }
        loaded = true
        favoritesWake = NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)
            .sink { [weak self] _ in
                Task { @MainActor in self?.scheduleFavoritesSync() }
            }
        refreshLoginStatus()
        work { [self] in
            let store = try ImportStore.applicationStore()
            self.store = store
            favoritesRunner = FavoritesSyncRunner(store: store)
            favoritesSnapshot = try store.favoritesSyncPreview()
            if let snapshot = favoritesSnapshot {
                favoriteSongsPlaylistID = try store.favoriteSongsPlaylistID(for: snapshot.apple)
                try loadFavoritesWriteState(snapshot.accountPair)
                lastFavoritesFailure = try? store.favoritesSyncFailure(snapshot.accountPair)
            }

            let diagnostics = FavoritesSyncDiagnostics()
            let attemptedAt = Date.now
            defer {
                if let pair = favoritesSnapshot?.accountPair {
                    updateFavoritesFailure(diagnostics, pair: pair, attemptedAt: attemptedAt)
                }
            }
            appleScope = try? await diagnostics.capture(.apple, .authorization) { [apple] in try await apple.scope() }
            let credentials: QobuzCredentials?
            do {
                credentials = try QobuzKeychain.read()
            } catch {
                diagnostics.record(error, provider: nil, operation: .local)
                throw error
            }
            if let credentials {
                let client = QobuzClient(credentials: credentials)
                let account = try await diagnostics.capture(.qobuz, .authorization) { try await client.account() }
                qobuzScope = account.scope
                qobuz = client
            }
        }
    }

    func connectApple() {
        work { [self] in
            appleScope = try await apple.authorize()
            favoritesAuthorizationFailed = false
            favoritesConnectionIssue = nil
            notice = "Connected to Apple Music."
        }
    }

    func connectQobuz(appID: String, country: String, secret: String, token: String, experimental: Bool) {
        work { [self] in
            connectingQobuz = true
            defer { connectingQobuz = false }
            let credentials: QobuzCredentials
            if !token.isEmpty {
                credentials = try QobuzCredentials(
                    appID: appID, token: token, storefront: country, experimental: experimental
                )
            } else {
                notice = "Finish signing in in your browser and return here."
                credentials = try await QobuzSignIn.authorize(
                    appID: appID, authorizationKey: secret, storefront: country, experimental: experimental
                )
            }
            try await verifyQobuz(credentials)
        }
    }

    func connectQobuzInBrowser(country: String) {
        work { [self] in
            qobuzCompletion = nil
            connectingQobuz = true
            defer { connectingQobuz = false }
            notice = "Waiting for sign-in in Chrome…"
            let credentials = try await QobuzSignIn.authorizeWebPlayer(storefront: country)
            notice = "Verifying the Qobuz connection…"
            try await verifyQobuz(credentials)
            guard let scheme = Bundle.main.bundleIdentifier?.lowercased(),
                  let completion = QobuzCompletion(scheme: scheme) else { return }
            qobuzCompletion = completion
            if !NSWorkspace.shared.open(completion.url) {
                qobuzCompletion = nil
                NSApp.activate()
            }
        }
    }

    func handleQobuzReturn(_ url: URL) -> Bool {
        QobuzCompletion.consume(url, pending: &qobuzCompletion)
    }

    private func verifyQobuz(_ credentials: QobuzCredentials) async throws {
        let client = QobuzClient(credentials: credentials)
        async let accountCheck = client.account()
        async let favoritesCheck: Void = client.checkAlbumFavoritesAccess()
        let (account, _) = try await (accountCheck, favoritesCheck)
        try Task.checkCancellation()
        try QobuzKeychain.save(credentials)
        qobuz = client
        qobuzScope = account.scope
        favoritesAuthorizationFailed = false
        favoritesConnectionIssue = nil
        notice = "Connected to Qobuz."
    }

    func disconnectQobuz() {
        work { [self] in
            try QobuzKeychain.forget()
            qobuzCompletion = nil
            qobuzScope = nil
            qobuz = nil
        }
    }

    func syncNow() {
        guard canSyncNow else { return }
        startFavoritesRun(.apply)
    }

    func pauseSync() {
        guard canPauseSync, let snapshot = favoritesSnapshot, let store else { return }
        do {
            let pair = snapshot.accountPair
            let paused = try store.favoritesWritePolicy(pair).pausing()
            try store.saveFavoritesWritePolicy(paused, pair: pair)
            favoritesWritePolicy = paused
            scheduleFavoritesSync()
        } catch {
            reportFavoritesIssue(error)
        }
    }

    func resumeSync() {
        guard canResumeSync else { return }
        startFavoritesRun(.resume)
    }

    func recheckReadback() {
        guard canRecheckReadback else { return }
        startFavoritesRun(.readback)
    }

    func closeFavoritesReadback(_ record: FavoriteWriteRecord) {
        guard canRecheckReadback, let snapshot = favoritesSnapshot,
              let qobuz, let favoritesRunner else { return }
        work { [self] in
            let diagnostics = FavoritesSyncDiagnostics()
            let attemptedAt = Date.now
            do {
                favoritesWriteJournal = try await favoritesRunner.closePendingReadback(
                    record.id, pair: snapshot.accountPair, apple: apple, qobuz: qobuz,
                    favoriteSongsPlaylistID: favoriteSongsPlaylistID, diagnostics: diagnostics
                )
                favoritesConnectionIssue = nil
            } catch is CancellationError {
                return
            } catch {
                if diagnostics.issues.isEmpty { diagnostics.record(error, provider: nil, operation: .local) }
                updateFavoritesFailure(diagnostics, pair: snapshot.accountPair, attemptedAt: attemptedAt)
                try loadFavoritesWriteState(snapshot.accountPair)
                reportFavoritesIssue(error)
            }
        }
    }

    private func loadFavoritesWriteState(_ pair: FavoriteAccountPair) throws {
        guard let store else { throw ImportProblem.incomplete }
        favoritesWriteJournal = try store.favoritesWriteJournal(pair)
        favoritesWritePolicy = try store.favoritesWritePolicy(pair)
    }

    private func scheduleFavoritesSync() {
        favoritesTimer?.cancel()
        favoritesTimer = nil
        guard loaded, !busy, let next = favoritesNextCheck else { return }
        favoritesTimer = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(max(0, next.timeIntervalSinceNow))) }
            catch { return }
            self?.syncNow()
        }
    }

    private func startFavoritesRun(_ run: SyncRun) {
        guard canCheckFavorites, let initial = favoritesSnapshot else { return }
        favoritesTimer?.cancel()
        favoritesTimer = nil
        let attemptedAt = Date.now
        favoritesLastAttempt = attemptedAt
        UserDefaults.standard.set(favoritesLastAttempt, forKey: "favoritesLastAttempt")
        work { [self] in
            let diagnostics = FavoritesSyncDiagnostics()
            checkingFavorites = true
            favoritesConnectionIssue = nil
            favoritesAuthorizationFailed = false
            defer { checkingFavorites = false }
            do {
                guard let qobuz, let qobuzScope, let store, let favoritesRunner else {
                    throw ImportProblem.unauthorized
                }
                let currentApple = try await diagnostics.capture(.apple, .authorization) { [apple] in
                    try await apple.scope()
                }
                appleScope = currentApple
                if initial.apple != currentApple || initial.qobuz != qobuzScope {
                    let provider: Provider = initial.apple != currentApple ? .apple : .qobuz
                    diagnostics.record(ImportProblem.changed, provider: provider, operation: .authorization)
                    throw ImportProblem.message("Connect the accounts approved for this sync.")
                }
                let pair = initial.accountPair
                let playlistID = favoriteSongsPlaylistID
                var result = try await FavoritesSyncPreview.scan(initial, apple: apple, qobuz: qobuz,
                    favoriteSongsPlaylistID: playlistID, diagnostics: diagnostics)
                try saveSnapshot(result, to: store)
                try loadFavoritesWriteState(pair)
                let before = favoritesWriteJournal.records.count
                if run == .apply && !isSyncPaused {
                    favoritesWriteJournal = try await favoritesRunner.scheduled(
                        current: result, apple: apple, qobuz: qobuz, favoriteSongsPlaylistID: playlistID,
                        diagnostics: diagnostics
                    )
                } else {
                    favoritesWriteJournal = try await favoritesRunner.reconcile(
                        current: result, apple: apple, qobuz: qobuz, favoriteSongsPlaylistID: playlistID,
                        diagnostics: diagnostics
                    )
                }
                if favoritesWriteJournal.records.count > before && favoritesRetryUntil == nil {
                    result = try await FavoritesSyncPreview.scan(result, apple: apple, qobuz: qobuz,
                        favoriteSongsPlaylistID: playlistID, forceQobuzRead: true, diagnostics: diagnostics)
                    try saveSnapshot(result, to: store)
                }
                favoritesWriteJournal = try await favoritesRunner.confirmPreview(result)
                if run == .resume {
                    guard result.checkedAt == result.lastSuccessfulAt, favoritesRetryUntil == nil else {
                        throw ImportProblem.incomplete
                    }
                    guard favoritesWriteJournal.pendingReadbacks.isEmpty else { throw ImportProblem.pending }
                    let policy = try favoritesWritePolicy.resuming(journal: favoritesWriteJournal)
                    try store.saveFavoritesWritePolicy(policy, pair: pair)
                    favoritesWritePolicy = policy
                    favoritesScheduleEnabled = true
                    UserDefaults.standard.set(true, forKey: "favoritesPreviewEnabled")
                }
                let completed = result.checkedAt == result.lastSuccessfulAt && favoritesRetryUntil == nil &&
                    favoritesWriteJournal.pendingReadbacks.isEmpty
                updateFavoritesFailure(diagnostics, pair: pair, attemptedAt: attemptedAt,
                                       completedAt: completed ? .now : nil)
            } catch is CancellationError {
                return
            } catch {
                try Task.checkCancellation()
                try? loadFavoritesWriteState(initial.accountPair)
                reportFavoritesIssue(error)
                if diagnostics.issues.isEmpty { diagnostics.record(error, provider: nil, operation: .local) }
                updateFavoritesFailure(diagnostics, pair: initial.accountPair, attemptedAt: attemptedAt)
                Logger(subsystem: "dev.kalambet.apps.musicimports", category: "FavoritesSync")
                    .error("Sync check stopped: \(error.localizedDescription, privacy: .private)")
            }
        }
    }

    private func saveSnapshot(_ snapshot: FavoritesSyncPreview, to store: ImportStore) throws {
        try store.saveFavoritesSyncPreview(snapshot)
        favoritesSnapshot = snapshot
    }

    private func updateFavoritesFailure(
        _ diagnostics: FavoritesSyncDiagnostics, pair: FavoriteAccountPair, attemptedAt: Date, completedAt: Date? = nil
    ) {
        do {
            guard let updated = try diagnostics.updatedFailure(previous: lastFavoritesFailure, attemptedAt: attemptedAt,
                                                               completedAt: completedAt) else { return }
            lastFavoritesFailure = updated
            try store?.saveFavoritesSyncFailure(updated, pair: pair)
        } catch is CancellationError {
            return
        } catch {
            Logger(subsystem: "dev.kalambet.apps.musicimports", category: "FavoritesSync")
                .error("Could not save sync diagnostics: \(error.localizedDescription, privacy: .private)")
        }
    }

    private func reportFavoritesIssue(_ error: any Error) {
        if case ImportProblem.unauthorized = error {
            favoritesAuthorizationFailed = true
            favoritesConnectionIssue = "A music account needs authorization. Open Accounts to reconnect."
        } else {
            favoritesConnectionIssue = error.localizedDescription
        }
    }

    func cancelRead() { task?.cancel() }

    func setLaunchAtLogin(_ enable: Bool) {
        do {
            if enable { try SMAppService.mainApp.register() }
            else { try SMAppService.mainApp.unregister() }
            refreshLoginStatus()
        } catch {
            refreshLoginStatus()
            self.error = error.localizedDescription
        }
    }

    private func refreshLoginStatus() {
        switch SMAppService.mainApp.status {
        case .enabled: launchAtLogin = true; loginStatus = "Launches at login"
        case .requiresApproval: launchAtLogin = false; loginStatus = "Approve in System Settings → Login Items"
        case .notFound: launchAtLogin = false; loginStatus = "Available in the installed app bundle"
        default: launchAtLogin = false; loginStatus = "Launch at login is off"
        }
    }

    private func work(_ body: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        busy = true
        error = nil
        notice = nil
        task = Task {
            defer {
                busy = false
                task = nil
                scheduleFavoritesSync()
            }
            do { try await body() }
            catch is CancellationError { notice = "Canceled" }
            catch { self.error = error.localizedDescription }
        }
    }
}
