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
    private let notifier: any ProcessNotifier
    private let clock: any WallClock
    private let updates = SyncStatusUpdates()
    private var run: Run?
    private var stopping: Task<Void, Never>?
    private var settingsWatch: Task<Void, Never>?
    private var accountWatch: Task<Void, Never>?
    private var changeWatch: Task<Void, Never>?
    private var work: Task<Void, Never>?
    private var retry: Task<Void, Never>?
    private var retryDelay: TimeInterval = 2
    private var transfers: [UUID: @Sendable () -> Void] = [:]
    private var requested = false
    private var lastSwitch: Bool?
    private var closed = false

    init(
        signed: SignedCloudConfiguration, store: @escaping @Sendable () throws(KnotError) -> SyncRepository,
        local: any AssetFetcher, files: any AssetStore, settings: any SettingsStore, notifier: any ProcessNotifier,
        clock: any WallClock
    ) {
        self.signed = signed
        self.store = store
        self.local = local
        self.files = files
        self.settings = settings
        self.notifier = notifier
        self.clock = clock
    }

    deinit {
        settingsWatch?.cancel()
        accountWatch?.cancel()
        changeWatch?.cancel()
        work?.cancel()
        retry?.cancel()
    }

    nonisolated func statusUpdates() -> AsyncStream<SyncStatus> { updates.subscribe() }

    func monitor() {
        guard !closed, settingsWatch == nil else { return }
        let settingsChanges = settings.changes()
        let storeChanges = notifier.storeChanges()
        settingsWatch = Task { [weak self] in
            for await value in settingsChanges {
                await self?.settingChanged(value.syncEnabled)
            }
        }
        changeWatch = Task { [weak self] in
            for await _ in storeChanges { await self?.wake() }
        }
        accountWatch = Task { [weak self] in
            for await _ in NotificationCenter.default.notifications(named: .CKAccountChanged) {
                await self?.wake()
            }
        }
    }

    private func settingChanged(_ enabled: Bool?) async {
        guard !closed, enabled != lastSwitch else { return }
        lastSwitch = enabled
        if enabled == false { await stopRun() } else { await start() }
    }

    func start() async {
        await stopping?.value
        guard run == nil, !closed, lastSwitch != false else { return }
        let repository: SyncRepository
        do throws(KnotError) {
            repository = try store()
        } catch {
            updates.publish(.failed(error.code))
            return
        }
        let transport = CloudTransport(
            container: CKContainer(identifier: signed.identifier), environment: signed.environment,
            repository: repository,
            wake: { [weak self] in Task { await self?.wake() } },
            accountChanged: { [weak self] epoch, question in Task { await self?.accountChanged(epoch, question) } })
        let core = SyncCore(
            repository: repository, transport: transport, clock: clock,
            prepareAttachments: { [files, notifier] (scope, generation) throws(KnotError) in
                let source = CloudAttachments(transport: transport, scope: scope)
                try await AttachmentUploader(store: repository, files: files, source: source, notifier: notifier)
                    .send(generation: generation)
            }, updates: updates)
        let next = Run(core: core, transport: transport, repository: repository)
        run = next
        await core.start()
        if run?.id == next.id { wake() }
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
            await stopping?.value
            return
        }
        run = nil
        requested = false
        retry?.cancel()
        retry = nil
        retryDelay = 2
        let active = work
        work = nil
        let cancelTransfers = transfers.values
        transfers.removeAll()
        updates.publish(.off)
        let stop = Task {
            // Invalidate the SQLite run before cancelling CKSyncEngine or any task.
            await previous.core.stop()
            for cancel in cancelTransfers { cancel() }
            await previous.transport.stop()
            active?.cancel()
        }
        stopping = stop
        await stop.value
        stopping = nil
    }

    func syncNow() async throws(KnotError) {
        guard let run else { return }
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
        if self.run?.id == run.id, answer == .upload { wake() }
    }

    func wake() {
        guard let run else { return }
        requested = true
        if work == nil { work = Task { await drain(run.id) } }
    }

    private func drain(_ id: UUID) async {
        while requested, run?.id == id, !Task.isCancelled {
            requested = false
            do {
                try await syncNow()
                guard run?.id == id else { return }
                retry?.cancel()
                retry = nil
                retryDelay = 2
            } catch  where error.code == KnotError.syncTransient.code {
                scheduleRetry(run: id, retryAt: error.context.retryAt)
            } catch  where error.code == KnotError.syncServerRecordChanged.code {
                scheduleRetry(run: id, retryAt: nil)
            } catch {
                guard run?.id == id else { return }
                retry?.cancel()
                retry = nil
            }
        }
        if run?.id == id { work = nil }
    }

    private func scheduleRetry(run id: UUID, retryAt: Date?) {
        guard run?.id == id else { return }
        retry?.cancel()
        let delay = max(retryDelay, retryAt?.timeIntervalSince(clock.now()) ?? 0)
        retryDelay = min(retryDelay * 2, 60)
        retry = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(delay))
                await self?.retryWork(run: id)
            } catch {
                // A stop or a later retry superseded this request.
            }
        }
    }

    private func retryWork(run id: UUID) {
        if run?.id == id { wake() }
    }

    private func accountChanged(_ epoch: UUID, _ question: SyncQuestion) async {
        guard let run, await run.transport.isCurrent(epoch), let generation = await run.core.generation else {
            return
        }
        try? await run.core.pause(question, generation: generation)
        if self.run?.id == run.id {
            for cancel in transfers.values { cancel() }
            transfers.removeAll()
        }
        await run.transport.discardAccount(epoch)
        if self.run?.id == run.id { wake() }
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
        if try await files.find(asset.id, kind: asset.kind) != nil || run == nil {
            return try await local.fetch(asset, progress: progress)
        }
        guard let run else { throw .cancelled }
        let (source, generation) = try await attachmentAccess(run)
        let fetcher = SyncingAssetFetcher(
            files: files, local: local, source: source,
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
        guard !Task.isCancelled else { throw .cancelled }
        let id = UUID()
        let task = Task<Result<Value, KnotError>, Never> {
            do throws(KnotError) { return .success(try await body()) } catch { return .failure(error) }
        }
        transfers[id] = { task.cancel() }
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
