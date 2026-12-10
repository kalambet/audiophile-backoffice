import SwiftUI
#if SWIFT_PACKAGE
import MusicImportCore
#endif

struct FavoritesSyncView: View {
    @Bindable var model: ImportModel
    let showAccounts: () -> Void
    @State private var advanced = false
    @State private var confirmCloseReadback = false
    @State private var readbackToClose: FavoriteWriteRecord?

    var body: some View {
        Form {
            Section {
                LabeledContent("Status") {
                    if model.checkingFavorites {
                        ProgressView("Checking both accounts…").controlSize(.small)
                    } else {
                        Text(model.syncStatus)
                    }
                }
                if let successful = model.favoritesSnapshot?.lastSuccessfulAt {
                    LabeledContent("Last successful check", value: dateLabel(successful))
                }
                if let next = model.favoritesNextCheck {
                    LabeledContent("Next check", value: dateLabel(next))
                }
                HStack {
                    Button("Sync Now") { model.syncNow() }
                        .buttonStyle(.borderedProminent)
                        .disabled(!model.canSyncNow)
                    if model.isSyncPaused {
                        Button("Resume Sync") { model.resumeSync() }
                            .disabled(!model.canResumeSync)
                    } else {
                        Button("Pause Sync") { model.pauseSync() }
                            .disabled(!model.canPauseSync)
                    }
                }
            }

            if model.favoritesHealthProblem != nil || model.favoritesRetryUntil != nil ||
                !model.favoritesWriteJournal.pendingReadbacks.isEmpty {
                attention
            }

            Section {
                DisclosureGroup("Advanced", isExpanded: $advanced) {
                    advancedDetails
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Sync")
        .confirmationDialog("Close pending readback?", isPresented: $confirmCloseReadback, presenting: readbackToClose) { record in
            Button("Check and Close") { model.closeFavoritesReadback(record) }
        } message: { record in
            Text("The app will read the destination for \(record.addition.targetLabel). If the favorite is absent, it will keep the intent in the journal and block automatic replay of this item.")
        }
    }

    private var attention: some View {
        Section("Needs Attention") {
            if let issue = model.favoritesHealthProblem {
                Text(issue).foregroundStyle(.orange)
            }
            if model.favoritesAuthorizationFailed || model.qobuzScope == nil || model.appleScope == nil {
                Button("Open Accounts", action: showAccounts)
            }
            if let retry = model.favoritesRetryUntil {
                LabeledContent("Provider backoff until", value: dateLabel(retry))
            }
            if !model.favoritesWriteJournal.pendingReadbacks.isEmpty {
                Text("New additions are waiting for an earlier write to be verified.")
                Button("Show Readback Details") { advanced = true }
            }
        }
    }

    private var advancedDetails: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let attempt = model.favoritesLastAttempt {
                LabeledContent("Last attempt", value: dateLabel(attempt))
            }
            if let failure = model.favoritesFailure {
                FavoritesFailureDetails(failure: failure, retry: failure.retry(
                    isChecking: model.checkingFavorites, isPaused: model.isSyncPaused, nextCheck: model.favoritesNextCheck
                ))
            } else if let retry = model.favoritesRetryUntil {
                LabeledContent("Retry after", value: dateLabel(retry))
            }
            if let snapshot = model.favoritesSnapshot {
                coverage(.apple, read: snapshot.appleRead)
                coverage(.qobuz, read: snapshot.qobuzRead)
            }
            directions
            readbacks
            recentWrites
        }
        .font(.callout)
        .padding(.vertical, 8)
    }

    private func coverage(_ source: Provider, read: FavoritesReadout) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(source.label).font(.headline)
            ForEach(MediaKind.allCases, id: \.self) { kind in
                if let collection = read.collections[kind] {
                    LabeledContent(kind.plural.capitalized, value: collection.items.count.formatted())
                    if let issue = collection.issue {
                        Text(issue).foregroundStyle(.orange)
                    }
                } else {
                    LabeledContent(kind.plural.capitalized, value: "Unavailable")
                }
            }
            if let saved = read.savedAlbums {
                LabeledContent("Saved albums", value: saved.formatted())
            }
            ForEach(read.deferred, id: \.self) { note in
                Text(note).foregroundStyle(.secondary)
            }
        }
    }

    private var directions: some View {
        let lanes = model.isSyncPaused ? Set<FavoriteAdditionLane>() : model.favoritesWritePolicy.lanes
        return VStack(alignment: .leading, spacing: 4) {
            Text("Enabled Directions").font(.headline)
            if lanes.isEmpty {
                Text("Sync paused").foregroundStyle(.secondary)
            }
            ForEach([Provider.apple, .qobuz], id: \.self) { source in
                let media = MediaKind.allCases.filter { kind in
                    lanes.contains { $0.source == source && $0.kind == kind }
                }
                if !media.isEmpty {
                    let target = source == .apple ? Provider.qobuz : Provider.apple
                    LabeledContent("\(source.label) → \(target.label)", value: media.map(\.plural).joined(separator: ", "))
                }
            }
        }
    }

    private var readbacks: some View {
        let pending = model.favoritesWriteJournal.pendingReadbacks
        return VStack(alignment: .leading, spacing: 8) {
            if !pending.isEmpty {
                Text("Pending Readback").font(.headline)
                Button("Recheck Readback") { model.recheckReadback() }
                    .disabled(!model.canRecheckReadback)
                ForEach(pending) { record in
                    writeDetails(record)
                    Button("Review and Close…") {
                        readbackToClose = record
                        confirmCloseReadback = true
                    }
                    .disabled(!model.canRecheckReadback)
                }
            }
        }
    }

    private var recentWrites: some View {
        let recent = model.favoritesWriteJournal.records
            .filter { $0.status == .verified || $0.status == .review }
            .sorted { $0.date > $1.date }
            .prefix(10)
        return VStack(alignment: .leading, spacing: 8) {
            if !recent.isEmpty {
                Text("Recent Writes").font(.headline)
                ForEach(recent) { record in
                    writeDetails(record)
                }
            }
        }
    }

    private func writeDetails(_ record: FavoriteWriteRecord) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(record.addition.targetLabel)
            Text("\(record.addition.source.label) → \(record.addition.destination.label) · \(record.status.rawValue) · \(dateLabel(record.date))")
                .foregroundStyle(.secondary)
            Text(record.previewConfirmed == true ? "Confirmed on both services." : record.note)
                .foregroundStyle(.secondary)
            Text(record.addition.evidence).foregroundStyle(.secondary)
        }
        .textSelection(.enabled)
    }

    private func dateLabel(_ date: Date) -> String {
        date.formatted(date: .abbreviated, time: .shortened)
    }
}

struct FavoritesFailureDetails: View {
    let failure: FavoritesSyncFailure
    let retry: FavoritesSyncFailure.Retry

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Last sync failure").font(.headline)
            LabeledContent("Failed check", value: dateLabel(failure.attemptedAt))
            ForEach(failure.issues, id: \.self) { issue in
                VStack(alignment: .leading, spacing: 2) {
                    Text(issue.title)
                    Text(issue.message).foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
            }
            switch retry {
            case .scheduled(let date):
                LabeledContent("Next retry", value: dateLabel(date))
            case .inProgress:
                LabeledContent("Retry", value: "Checking now…")
            case .paused:
                LabeledContent("Next retry", value: "Resume sync to retry.")
            case .needsConnection:
                LabeledContent("Next retry", value: "Connect the account in Accounts.")
            case .recovered(let date):
                LabeledContent("Recovered", value: dateLabel(date))
            }
        }
        .textSelection(.enabled)
    }

    private func dateLabel(_ date: Date) -> String {
        date.formatted(date: .abbreviated, time: .shortened)
    }
}
