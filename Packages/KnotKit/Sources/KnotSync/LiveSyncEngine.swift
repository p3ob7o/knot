import CloudKit
import Foundation
import KnotCore
import KnotStore

actor LiveSyncEngine: SyncEngine, AssetFetcher {
    private struct Run: Sendable {
        let id = UUID()
        let core: SyncCore
        let transport: CloudTransport
        let repository: SyncRepository
    }

    private let signed: SignedCloudConfiguration
    private let store: @Sendable () throws(KnotError) -> SyncRepository
    private let local: any AssetFetcher
    private let files: any AssetStore
    private let settings: any SettingsStore
    private let notes: any NoteStore
    private let clock: any WallClock
    private let updates: SyncStatusUpdates
    private let checkStoreChange: (@Sendable () async -> Bool)?
    private var run: Run?
    private var stopping: (id: UUID, task: Task<Void, Never>)?
    private var settingsWatch: Task<Void, Never>?
    private var accountWatch: Task<Void, Never>?
    private var changeWatch: Task<Void, Never>?
    private var work: Task<Void, Never>?
    private var retry: Task<Void, Never>?
    private var retryDelay: TimeInterval = 2
    struct Transfer: Sendable {
        let cancel: @Sendable () -> Void
        let join: @Sendable () async -> Void

        static func cancelAndJoin(
            _ transfers: [Self], cancelEngine: @Sendable () async -> Void
        ) async {
            for transfer in transfers { transfer.cancel() }
            await cancelEngine()
            for transfer in transfers { await transfer.join() }
        }
    }

    /// Bridges CKSyncEngineDelegate callbacks into detached tasks so CloudKit's
    /// internal delegate-callback TaskLocal is never inherited by work that awaits
    /// CKSyncEngine (fetchChanges, sendChanges, cancelOperations).
    struct DetachedCallbacks: Sendable {
        let wake: @Sendable (SyncWakeCause) -> Void
        let accountChanged: @Sendable (UUID, SyncQuestion) -> Void

        static func make(
            wake: @escaping @Sendable (SyncWakeCause) async -> Void,
            accountChanged: @escaping @Sendable (UUID, SyncQuestion) async -> Void
        ) -> Self {
            Self(
                wake: { cause in _ = LiveSyncEngine.detach { await wake(cause) } },
                accountChanged: { epoch, question in
                    _ = LiveSyncEngine.detach { await accountChanged(epoch, question) }
                })
        }
    }

    nonisolated static func detach(_ operation: @escaping @Sendable () async -> Void) -> Task<Void, Never> {
        Task.detached(operation: operation)
    }
    private var transfers: [UUID: Transfer] = [:]
    private var fetchingAssets: Set<AssetID> = []
    private var requested = false
    private var lastSettings: Settings?
    private var lastSwitch: Bool?
    private var closed = false

    init(
        signed: SignedCloudConfiguration, store: @escaping @Sendable () throws(KnotError) -> SyncRepository,
        local: any AssetFetcher, files: any AssetStore, settings: any SettingsStore, notes: any NoteStore,
        clock: any WallClock, log: KnotLog = KnotLog(.sync),
        checkStoreChange: (@Sendable () async -> Bool)? = nil
    ) {
        self.signed = signed
        self.store = store
        self.local = local
        self.files = files
        self.settings = settings
        self.notes = notes
        self.clock = clock
        self.updates = SyncStatusUpdates(log: log)
        self.checkStoreChange = checkStoreChange
    }

    deinit {
        settingsWatch?.cancel()
        accountWatch?.cancel()
        changeWatch?.cancel()
        work?.cancel()
        retry?.cancel()
    }

    nonisolated func statusUpdates() -> AsyncStream<SyncStatus> { updates.subscribe() }

    nonisolated var diagnosticsSnapshot: (SyncStatus, SyncDiagnosticsReport.Failure?) { updates.snapshot }

    func monitor() {
        guard !closed, settingsWatch == nil else { return }
        let settingsChanges = settings.changes()
        let storeChanges = notes.changeSignals()
        settingsWatch = Task { [weak self] in
            for await value in settingsChanges {
                await self?.settingChanged(value)
            }
        }
        changeWatch = Task { [weak self] in
            for await cursor in storeChanges { await self?.storeChanged(counter: cursor.counter) }
        }
        accountWatch = Task { [weak self] in
            for await _ in NotificationCenter.default.notifications(named: .CKAccountChanged) {
                await self?.wake(.accountNotification)
            }
        }
    }

    static func shouldWakeForStoreChange(_ diagnostics: SyncDiagnostics) -> Bool {
        diagnostics.pending > diagnostics.recordTooLarge
    }

    static func shouldWakeForStoreChange(
        repository: SyncRepository, generation: () async -> SyncGeneration?
    ) async -> Bool {
        let diagnostics: SyncDiagnostics
        do {
            diagnostics = try await repository.diagnostics()
        } catch {
            // Diagnostics count pending rows before a zone is bound. A read failure still wakes sync.
            return true
        }
        if shouldWakeForStoreChange(diagnostics) { return true }
        guard let current = await generation() else { return false }
        do {
            return try await !repository.pendingAttachmentRemovals(generation: current).isEmpty
        } catch  where error.code == KnotError.cancelled.code {
            return await generation() != current
        } catch {
            return true
        }
    }

    private func storeChanged(counter: Int64) async {
        if let checkStoreChange {
            guard await checkStoreChange() else { return }
            wake(.storeChange(counter: counter))
            return
        }
        guard let run else { return }
        guard
            await Self.shouldWakeForStoreChange(
                repository: run.repository, generation: { await run.core.generation })
        else { return }
        guard self.run?.id == run.id else { return }
        wake(.storeChange(counter: counter))
    }

    static func syncedSettingsChanged(_ previous: Settings, _ current: Settings) -> Bool {
        previous.cleanupEnabled != current.cleanupEnabled || previous.appendWindow != current.appendWindow
            || previous.englishVariant != current.englishVariant
    }

    private func settingChanged(_ value: Settings) async {
        guard !closed else { return }
        let previous = lastSettings
        lastSettings = value
        let enabled = value.syncEnabled
        if enabled != lastSwitch {
            lastSwitch = enabled
            if enabled == false { await stopRun() } else { await start() }
        } else if enabled != false, let previous, Self.syncedSettingsChanged(previous, value) {
            wake(.settingsChange)
        }
    }

    func start() async {
        await stopping?.task.value
        guard run == nil, !closed, lastSwitch != false else { return }
        let repository: SyncRepository
        do throws(KnotError) {
            repository = try store()
        } catch {
            updates.recordFailure(error, at: clock.now())
            updates.publish(.failed(error.code))
            return
        }
        let callbacks = DetachedCallbacks.make(
            wake: { [weak self] cause in await self?.wake(cause) },
            accountChanged: { [weak self] epoch, question in await self?.accountChanged(epoch, question) })
        let transport = CloudTransport(
            container: CKContainer(identifier: signed.identifier), environment: signed.environment,
            repository: repository, wake: callbacks.wake, accountChanged: callbacks.accountChanged)
        let core = SyncCore(
            repository: repository, transport: transport, clock: clock,
            prepareAttachments: { [weak self, files, notes] (scope, generation) throws(KnotError) in
                let source = CloudAttachments(transport: transport, scope: scope)
                guard let self else { throw .cancelled }
                let uploader = AttachmentUploader(store: repository, files: files, source: source, notes: notes)
                try await self.transfer { () throws(KnotError) in
                    try await uploader.send(generation: generation)
                }
            }, updates: updates)
        let next = Run(core: core, transport: transport, repository: repository)
        run = next
        await core.start()
        if run?.id == next.id { wake(.runStart) }
    }

    func stop() async { await stopRun() }

    func close() async {
        // A restore explicitly closes the app's sync even if its setting remains on.
        closed = true
        settingsWatch?.cancel()
        accountWatch?.cancel()
        changeWatch?.cancel()
        await stopRun()
    }

    private func stopRun() async {
        guard let previous = run else {
            await stopping?.task.value
            return
        }
        run = nil
        requested = false
        retry?.cancel()
        retry = nil
        retryDelay = 2
        let active = work
        work = nil
        let cancelTransfers = Array(transfers.values)
        transfers.removeAll()
        updates.publish(.off)
        let stop = Self.detach {
            // Invalidate the SQLite run before cancelling CKSyncEngine or any task.
            await previous.core.stop()
            active?.cancel()
            await Transfer.cancelAndJoin(cancelTransfers) { await previous.transport.stop() }
        }
        stopping = (previous.id, stop)
        await stop.value
        if stopping?.id == previous.id { stopping = nil }
    }

    func syncNow() async throws(KnotError) {
        do throws(KnotError) {
            try await syncOnce()
        } catch {
            updates.recordFailure(error, at: clock.now())
            throw error
        }
    }

    private func syncOnce() async throws(KnotError) {
        guard let run else { return }
        updates.beginPass()
        defer { updates.endPass() }
        await run.transport.refreshPending()
        do throws(KnotError) {
            try await run.core.syncNow()
        } catch {
            await run.transport.refreshPending()
            throw error
        }
        await run.transport.refreshPending()
        if let error = await run.core.recentOversize { throw error }
    }

    func answer(_ question: SyncQuestion, _ answer: SyncAnswer) async {
        guard let run else { return }
        await run.core.answer(question, answer)
        if self.run?.id == run.id, answer == .upload { wake(.questionAnswer) }
    }

    func wake(_ cause: SyncWakeCause) {
        updates.recordWake(cause)
        guard let run else { return }
        requested = true
        let id = run.id
        if work == nil { work = Self.detach { [weak self] in await self?.drain(id) } }
    }

    private func drain(_ id: UUID) async {
        while requested, run?.id == id, !Task.isCancelled {
            requested = false
            do {
                try await syncOnce()
                guard run?.id == id else { return }
                retry?.cancel()
                retry = nil
                retryDelay = 2
            } catch {
                let delay: TimeInterval?
                switch error.code {
                case KnotError.syncTransient.code:
                    delay = scheduleRetry(run: id, retryAt: error.context.retryAt)
                case KnotError.syncServerRecordChanged.code:
                    delay = scheduleRetry(run: id, retryAt: nil)
                default:
                    delay = nil
                    if run?.id == id {
                        retry?.cancel()
                        retry = nil
                    }
                }
                updates.recordFailure(error, at: clock.now(), retryDelay: delay)
                guard run?.id == id else { return }
            }
        }
        if run?.id == id { work = nil }
    }

    private func scheduleRetry(run id: UUID, retryAt: Date?) -> TimeInterval? {
        guard run?.id == id else { return nil }
        retry?.cancel()
        let delay = max(retryDelay, retryAt?.timeIntervalSince(clock.now()) ?? 0)
        retryDelay = min(retryDelay * 2, 60)
        retry = Self.detach { [weak self] in
            do {
                try await Task.sleep(for: .seconds(delay))
                await self?.retryWork(run: id)
            } catch {
                // A stop or a later retry superseded this request.
            }
        }
        return delay
    }

    private func retryWork(run id: UUID) {
        if run?.id == id { wake(.retryTimer) }
    }

    private func accountChanged(_ epoch: UUID, _ question: SyncQuestion) async {
        guard let run, await run.transport.isCurrent(epoch), let generation = await run.core.generation else {
            return
        }
        try? await run.core.pause(question, generation: generation)
        let active = self.run?.id == run.id ? Array(transfers.values) : []
        await Transfer.cancelAndJoin(active) { await run.transport.discardAccount(epoch) }
        if self.run?.id == run.id { wake(.accountPause) }
    }

    func metadata(_ id: AssetID) async throws(KnotError) -> Asset? {
        guard let run else { return nil }
        do throws(KnotError) {
            let (source, generation) = try await attachmentAccess(run)
            return try await transfer { () throws(KnotError) in
                let asset = try await source.metadata(id)
                try await run.core.checkFence(generation)
                return try await run.repository.recordAttachment(asset, generation: generation)
            }
        } catch  where error.code == KnotError.syncUnknownItem.code || error.code == KnotError.cancelled.code {
            return nil
        }
    }

    func fetch(_ asset: Asset, progress: @escaping @Sendable (Double) -> Void) async throws(KnotError) -> Asset {
        guard fetchingAssets.insert(asset.id).inserted else { throw .syncTransient }
        defer { fetchingAssets.remove(asset.id) }
        if try await files.find(asset.id, kind: asset.kind) != nil || run == nil {
            return try await local.fetch(asset, progress: progress)
        }
        guard let run else { throw .cancelled }
        let (source, generation) = try await attachmentAccess(run)
        let fetcher = SyncingAssetFetcher(
            files: files, local: local, source: source,
            authorize: { () throws(KnotError) in
                try await source.authorize()
                try await run.core.checkFence(generation)
            },
            prepareMissing: { (value) throws(KnotError) in
                // The file is absent. A stale local flag must not protect a
                // subsequent uncommitted placement from cancellation cleanup.
                try await run.repository.markAttachmentMissing(value, generation: generation)
            },
            discard: { value in try? await run.repository.discardUnpublishedAttachment(value) },
            record: { (value) throws(KnotError) in
                try await run.core.checkFence(generation)
                return try await run.repository.recordAttachment(value, generation: generation)
            })
        return try await transfer { () throws(KnotError) in
            try await fetcher.fetch(asset, progress: progress)
        }
    }

    private func transfer<Value: Sendable>(
        _ body: @escaping @Sendable () async throws(KnotError) -> Value
    ) async throws(KnotError) -> Value {
        guard run != nil, !Task.isCancelled else { throw .cancelled }
        let id = UUID()
        let task = Task<Result<Value, KnotError>, Never> {
            do throws(KnotError) { return .success(try await body()) } catch { return .failure(error) }
        }
        transfers[id] = Transfer(cancel: { task.cancel() }, join: { _ = await task.value })
        defer { transfers.removeValue(forKey: id) }
        let result = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        return try result.get()
    }

    private func attachmentAccess(_ run: Run) async throws(KnotError) -> (AttachmentRecords, SyncGeneration) {
        guard let generation = await run.core.generation,
            try await run.repository.question() == nil
        else { throw .cancelled }
        let scope = try await run.transport.attachmentScope()
        try await run.core.checkFence(generation)
        guard self.run?.id == run.id else { throw .cancelled }
        return (CloudAttachments(transport: run.transport, scope: scope).records, generation)
    }
}
