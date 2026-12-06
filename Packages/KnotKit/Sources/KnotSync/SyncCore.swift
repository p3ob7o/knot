import Foundation
import KnotCore
import KnotStore
import Synchronization

actor SyncCore: SyncEngine {
    let repository: SyncRepository
    let transport: any SyncTransport
    private let clock: any WallClock
    let prepareAttachments: (@Sendable (StreamScope, SyncGeneration) async throws(KnotError) -> Void)?
    let updates: SyncStatusUpdates
    private let beginRun: @Sendable () async throws(KnotError) -> SyncGeneration
    private let endRun: @Sendable (SyncGeneration) async throws(KnotError) -> Void
    private let joiningStartup: (@Sendable () async -> Void)?

    private var run: UUID?
    private var ready = false
    private var questionRevision = 0
    private(set) var generation: SyncGeneration?
    private(set) var fenceChange: Task<SyncGeneration, any Error>?
    private(set) var pauseWork: (id: UUID, task: Task<KnotError?, Never>)?
    private var startup: Task<Void, Never>?
    private var startupFailure: KnotError?
    var isStarting: Bool { startup != nil }
    private var stopping: (id: UUID, task: Task<Void, Never>)?
    private var unendedGeneration: SyncGeneration?
    private var operation: Task<KnotError?, Never>?
    var recentOversize: KnotError?

    init(
        repository: SyncRepository, transport: any SyncTransport, clock: any WallClock,
        beginRun: (@Sendable () async throws(KnotError) -> SyncGeneration)? = nil,
        endRun: (@Sendable (SyncGeneration) async throws(KnotError) -> Void)? = nil,
        joiningStartup: (@Sendable () async -> Void)? = nil,
        prepareAttachments: (@Sendable (StreamScope, SyncGeneration) async throws(KnotError) -> Void)? = nil,
        updates: SyncStatusUpdates = SyncStatusUpdates()
    ) {
        self.repository = repository
        self.transport = transport
        self.clock = clock
        self.beginRun = beginRun ?? { () throws(KnotError) in try await repository.beginRun() }
        self.endRun = endRun ?? { (generation) throws(KnotError) in try await repository.stop(generation) }
        self.joiningStartup = joiningStartup
        self.prepareAttachments = prepareAttachments
        self.updates = updates
    }

    nonisolated func statusUpdates() -> AsyncStream<SyncStatus> { updates.subscribe() }

    func start() async {
        if let startup {
            await joiningStartup?()
            await startup.value
            return
        }
        guard run == nil else { return }
        let id = UUID()
        run = id
        startupFailure = nil
        updates.log.log(.notice, "sync_run_started")
        // A start may come from the callback of a send that stop just cancelled.
        // The new run must initialize independently of that caller's cancellation.
        let predecessor = stopping?.task
        let task = Task {
            await predecessor?.value
            await self.prepare(id)
        }
        startup = task
        await task.value
    }

    private func prepare(_ id: UUID) async {
        do throws(KnotError) {
            if let previous = unendedGeneration, let failure = await invalidate(previous) { throw failure }
            let fence = try await advanceFence(for: id, change: beginRun)
            let question = try await repository.question()
            if question == .restoredStore, let destination = try await transport.destination() {
                try checkOwnership(id, fence)
                _ = try await bindAccount(destination, for: id, generation: fence)
            }
            var unavailable: KnotError?
            if case .largeDelete = question {
                try await publishIdleOrPause(for: id)
                try checkOwnership(id, fence)
                do throws(KnotError) {
                    let destination = try await transport.destination()
                    try await recoverLargeDelete(at: destination, for: id, generation: fence)
                } catch  where error.code == KnotError.syncTransient.code {
                    // A normal sync pass will retry once the account and zone are reachable.
                    unavailable = error
                }
            }
            try await publishIdleOrPause(for: id, failure: unavailable)
            if run == id { ready = true }
        } catch {
            guard run == id else { return }
            if let generation { _ = await invalidate(generation) }
            guard run == id else { return }
            updates.recordFailure(error, at: clock.now())
            updates.publish(.failed(error.code))
            updates.log.log(.notice, "sync_run_stopped")
            startupFailure = error
            generation = nil
            run = nil
            startup = nil
            return
        }
        if run == id { startup = nil }
    }

    func stop() async {
        let predecessor = stopping?.task
        if startupFailure != nil {
            startupFailure = nil
            updates.publish(.off)
        }
        guard run != nil else {
            await predecessor?.value
            return
        }
        let id = UUID()
        run = nil
        ready = false
        let previous = generation
        let pendingFence = fenceChange
        let active = operation
        operation = nil
        startup = nil
        fenceChange = nil
        pauseWork = nil
        generation = nil
        recentOversize = nil
        updates.publish(.off)

        let task = Task {
            // An account or zone transition may have advanced the store's fence while
            // stop was entering. Invalidate that fence before cancelling transport work.
            await predecessor?.value
            let latest = (try? await pendingFence?.value) ?? previous
            if let latest { _ = await self.invalidate(latest) }
            active?.cancel()
            self.updates.log.log(.notice, "sync_run_stopped")
            if self.stopping?.id == id { self.stopping = nil }
        }
        stopping = (id, task)
        await task.value
    }

    private func invalidate(_ generation: SyncGeneration) async -> KnotError? {
        var failure: KnotError?
        let maxAttempts = 8
        for attempt in 1...maxAttempts {
            do {
                try await endRun(generation)
                failure = nil
                break
            } catch {
                // The repository rejects a generation it has already superseded.
                if error.code == KnotError.cancelled.code {
                    failure = nil
                    break
                }
                failure = error
                guard error.code == KnotError.syncTransient.code || error.code == KnotError.storeBusy.code else {
                    break
                }
                guard attempt < maxAttempts else { break }
                do {
                    try await Task.sleep(for: .milliseconds(25 * attempt))
                } catch {
                    break
                }
            }
        }
        unendedGeneration = failure == nil ? nil : generation
        return failure
    }

    func syncNow() async throws(KnotError) {
        if startupFailure != nil {
            await start()
            if let startupFailure { throw startupFailure }
        }
        if let operation {
            if let error = await operation.value { throw error }
            return
        }
        guard let id = run, ready, generation != nil, fenceChange == nil, pauseWork == nil else { return }
        recentOversize = nil
        let task = Task { await self.synchronize(id) }
        operation = task
        let result = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        if run == id { operation = nil }
        if let result { throw result }
    }

    func answer(_ question: SyncQuestion, _ answer: SyncAnswer) async {
        if case .largeDelete = question { return }
        guard let id = run, ready, let generation, fenceChange == nil, pauseWork == nil else { return }
        do {
            guard try await repository.question() == question, run == id, self.generation == generation else { return }
            guard answer == .upload else { return }
            guard let destination = try await transport.destination() else { return }
            try check(id, generation)
            var fence = try await bindAccount(destination, for: id, generation: generation)
            // The same question name can be raised again for a different account.
            // Refresh the prompt, but consume consent only against the original fence.
            try check(id, fence)
            let persisted = try await repository.question()
            guard fence == generation || (question == .signedOut && persisted == .signedOut) else {
                try await publishIdleOrPause(for: id, repeatQuestion: true)
                return
            }
            guard persisted == question else { return }
            if case .zoneRemoved = question {
                let observation = try await transport.observeStream(in: destination)
                try check(id, fence)
                let identity: UUID
                switch observation {
                case .present(let current): identity = current
                case .missing: identity = try await transport.createStream(in: destination)
                }
                fence = try await observe(.present(identity), for: id, generation: fence)
            }
            try check(id, fence)
            try await repository.answer(question, answer, generation: fence)
            questionRevision += 1
            try await publishIdleOrPause(for: id)
        } catch {
            // A failed consent attempt leaves the persisted question in force.
            _ = try? await publishIdleOrPause(for: id, failure: error)
        }
    }

    /// An event received outside a manual sync still carries the fence of its originating run.
    func pause(_ question: SyncQuestion, generation: SyncGeneration) async throws(KnotError) {
        if case .largeDelete = question { return }
        guard let id = run, self.generation == generation else { return }
        let previousPause = pauseWork?.task
        let previousFence = fenceChange
        let preparing = startup
        let pauseID = UUID()
        // Block sends and consent before yielding to the current fence change.
        let task = Task {
            await preparing?.value
            _ = await previousPause?.value
            _ = await previousFence?.result
            let result = await self.applyPause(question, for: id)
            if self.pauseWork?.id == pauseID { self.pauseWork = nil }
            return result
        }
        pauseWork = (pauseID, task)
        // A startup transport callback may itself be delivering the event.
        if preparing == nil, let failure = await task.value { throw failure }
    }

    private func applyPause(_ question: SyncQuestion, for id: UUID) async -> KnotError? {
        guard run == id, ready, var fence = generation else { return nil }
        do {
            let accountEvent =
                switch question {
                case .accountChanged, .environmentChanged, .signedOut: true
                default: false
                }
            if accountEvent {
                // Invalidate the old send before reading the authentication snapshot.
                fence = try await advanceFence(for: id, change: beginRun)
            }
            try checkOwnership(id, fence)
            if accountEvent, case .largeDelete = try await repository.question() {
                // The old staging cannot settle after the authenticated destination changes.
                try await clearLargeDelete(in: nil, generation: fence)
                try checkOwnership(id, fence)
            }
            try await repository.setQuestion(question, generation: fence)
            questionRevision += 1
            if accountEvent {
                try checkOwnership(id, fence)
                if question == .signedOut {
                    fence = try await bindSignedOut(for: id, generation: fence)
                } else if let destination = try await transport.destination() {
                    try checkOwnership(id, fence)
                    fence = try await bindAccount(destination, for: id, generation: fence)
                }
                questionRevision += 1
            }
            try checkOwnership(id, fence)
            try await publishIdleOrPause(for: id, repeatQuestion: true)
            return nil
        } catch {
            _ = try? await publishIdleOrPause(for: id, failure: error)
            return error
        }
    }

    private func bindSignedOut(for id: UUID, generation: SyncGeneration) async throws(KnotError) -> SyncGeneration {
        try await advanceFence(for: id) { [repository] () throws(KnotError) in
            // The store retains the signed environment across sign-out.
            try await repository.transitionAccount(nil, environment: .development, generation: generation)
        }
    }

    private func synchronize(_ id: UUID) async -> KnotError? {
        do {
            guard let initial = generation else { return nil }
            let question = try await repository.question()
            let recoveringLargeDelete = if case .largeDelete = question { true } else { false }
            // Sign-in can return while its persisted question is on screen.
            guard question == nil || question == .signedOut || recoveringLargeDelete else { return nil }
            try check(id, initial)
            let destination = try await transport.destination()
            try check(id, initial)
            if recoveringLargeDelete {
                try await recoverLargeDelete(at: destination, for: id, generation: initial)
                try check(id, initial)
            }
            if let destination {
                let account = try await bindAccount(destination, for: id, generation: initial)
                try await sync(destination, for: id, generation: account)
            } else {
                let signedOut = try await bindSignedOut(for: id, generation: initial)
                try await repository.setQuestion(.signedOut, generation: signedOut)
            }
            try await publishIdleOrPause(for: id)
            return nil
        } catch {
            guard run == id else { return nil }
            if error.code == KnotError.cancelled.code, pauseWork != nil { return nil }
            let question = try? await publishIdleOrPause(for: id, failure: error)
            guard run == id else { return nil }
            return question != nil && error.code == KnotError.cancelled.code ? nil : error
        }
    }

    private func recoverLargeDelete(
        at destination: SyncDestination?, for id: UUID, generation: SyncGeneration
    ) async throws(KnotError) {
        var scope: StreamScope?
        if let destination, case .present(let identity) = try await transport.observeStream(in: destination) {
            scope = StreamScope(destination: destination, identity: identity)
        }
        try checkOwnership(id, generation)
        try await clearLargeDelete(in: scope, generation: generation)
    }

    private func clearLargeDelete(in scope: StreamScope?, generation: SyncGeneration) async throws(KnotError) {
        if let recovery = try await repository.recoverLargeDelete(
            in: scope.map { ($0.destination.account, $0.destination.environment, $0.identity) }, generation: generation)
        {
            questionRevision += 1
            updates.log.log(
                .notice, "sync_legacy_large_delete_cleared",
                .number("held_deletions", recovery.held), .flag("applied", recovery.applied))
        }
    }

    private func sync(_ destination: SyncDestination, for id: UUID, generation: SyncGeneration) async throws(KnotError)
    {
        guard try await repository.question() == nil else { return }
        try check(id, generation)
        updates.publish(.fetching)
        let observed = try await transport.observeStream(in: destination)
        var fence = try await observe(observed, for: id, generation: generation)
        guard try await repository.question() == nil else { return }
        try check(id, fence)
        let identity: UUID
        switch observed {
        case .present(let known): identity = known
        case .missing:
            identity = try await transport.createStream(in: destination)
            fence = try await observe(.present(identity), for: id, generation: fence)
        }
        let scope = StreamScope(destination: destination, identity: identity)

        do throws(KnotError) {
            if try await fetchAndSend(scope, for: id, generation: fence) != nil {
                // An operation-level rejection may have no per-record result
                // to invalidate the checkpoint. Always verify the inventory.
                if let repeated = try await fetchAndSend(
                    scope, for: id, generation: fence, forceInventory: true)
                {
                    throw repeated.error
                }
            }
        } catch {
            if error.code == KnotError.syncZoneMissing.code {
                let latest = try await transport.observeStream(in: destination)
                _ = try await observe(latest, for: id, generation: fence)
            }
            // Every subsequent attempt starts with a fetch. A cancelled send may
            // have committed remotely even though it produced no acknowledgement.
            throw error
        }
    }

    private func fetchAndSend(
        _ scope: StreamScope, for id: UUID, generation: SyncGeneration, forceInventory: Bool = false
    ) async throws(KnotError) -> SendRecovery? {
        try check(id, generation)
        updates.publish(.fetching)
        do throws(KnotError) {
            try await fetch(scope, for: id, generation: generation, forceInventory: forceInventory)
        } catch  where error.code == KnotError.syncUnknownItem.code && !forceInventory {
            try await fetch(scope, for: id, generation: generation, forceInventory: true)
        }
        guard try await repository.question() == nil else { return nil }
        let diagnostics = try await repository.diagnostics()
        try check(id, generation)
        updates.publish(.sending(remaining: diagnostics.pending), diagnostics: diagnostics)
        try await prepareAttachments?(scope, generation)
        return try await send(scope, generation: generation)
    }

    private func fetch(
        _ scope: StreamScope, for id: UUID, generation: SyncGeneration, forceInventory: Bool
    ) async throws(KnotError) {
        let checkpoint = SyncCheckpoint(try await repository.engineState(generation: generation))
        let stale: Bool
        if case .consent(let date) = checkpoint.mode {
            stale = clock.now().timeIntervalSince(date) >= 30 * 86_400
        } else {
            stale = try await repository.needsInventory(at: clock.now(), generation: generation)
        }
        let inventory = forceInventory || checkpoint.mode == .inventory || checkpoint.token == nil || stale
        let mode = inventory ? SyncCheckpoint.Mode.inventory : checkpoint.mode
        if inventory {
            try await requireInventory(generation: generation)
        }
        let fetch = try await repository.beginFetch(
            fullInventory: inventory, restartInventory: inventory, generation: generation)
        try check(id, generation)
        let request = WireFetch(
            scope: scope, state: inventory ? nil : checkpoint.token,
            checkpoint: { (state) throws(KnotError) in
                try await self.saveCheckpoint(state, generation: generation)
            })
        let counts = Mutex((records: 0, deletions: 0))
        try await transport.fetch(request) {
            (event) throws(KnotError) in
            try await self.receive(
                event, fetch: fetch, scope: scope, for: id, generation: generation,
                mode: mode)
            switch event {
            case .batch(let records, let deletions):
                counts.withLock {
                    $0.records += records.count
                    $0.deletions += deletions.count
                }
            case .inventoryRemovals(let addresses):
                counts.withLock { $0.deletions += addresses.count }
            case .state:
                break
            }
        }

        // Only a successfully completed fetch of this same zone may settle deletions.
        let observed = try await transport.observeStream(in: scope.destination)
        guard observed == .present(scope.identity) else { throw .syncZoneMissing }
        try check(id, generation)
        _ = try await repository.settleFetch(
            fetch, everyZoneSucceeded: true, opaqueInventoryZones: inventory ? [WireZone.stream.rawValue] : [],
            generation: generation)
        if mode != .ordinary,
            let marked = try await repository.engineState(generation: generation),
            let token = SyncCheckpoint(marked).token
        {
            try check(id, generation)
            try await repository.saveEngineState(token, generation: generation)
        }
        let count = counts.withLock { $0 }
        updates.log.log(
            .notice, "sync_fetch_completed", .number("records_received", count.records),
            .number("deletions_received", count.deletions))
    }

    func requireInventory(generation: SyncGeneration) async throws(KnotError) {
        try checkFence(generation)
        try await repository.saveEngineState(SyncCheckpoint.Mode.inventory.encode(Data()), generation: generation)
    }

    private func receive(
        _ event: WireFetchEvent, fetch: UUID, scope: StreamScope, for id: UUID, generation: SyncGeneration,
        mode: SyncCheckpoint.Mode
    ) async throws(KnotError) {
        try check(id, generation)
        switch event {
        case .batch(let records, let deletions):
            var mapped: [SyncFetchedRecord] = []
            var opaque: [SyncFetchedOpaqueRecord] = []
            for entry in records where entry.record.address.zone == .stream {
                switch try entry.record.decode(serverDate: entry.serverDate) {
                case .value(let record): mapped.append(record)
                case .identity(let identity, _):
                    guard identity == scope.identity else { throw .syncZoneMissing }
                case .opaque(let record):
                    opaque.append(try record.fetchedOpaqueRecord(serverDate: entry.serverDate))
                }
            }
            var removed: [SyncRemoteDeletion] = []
            var removedOpaque: [SyncOpaqueDeletion] = []
            for deletion in deletions where deletion.address.zone == .stream {
                if let key = deletion.address.storeKey {
                    removed.append(SyncRemoteDeletion(key: key, serverDate: deletion.serverDate))
                } else if deletion.address.kind != WireKind.zoneIdentity.rawValue {
                    removedOpaque.append(
                        SyncOpaqueDeletion(key: deletion.address.opaqueKey, serverDate: deletion.serverDate))
                }
            }
            _ = try await repository.applyFetchedBatch(
                mapped, deletions: removed, opaqueRecords: opaque, opaqueDeletions: removedOpaque, fetch: fetch,
                generation: generation)
        case .inventoryRemovals(let addresses):
            try await repository.removeFromInventory(
                known: addresses.compactMap(\.storeKey),
                opaque: addresses.filter { $0.storeKey == nil }.map(\.opaqueKey),
                fetch: fetch, generation: generation)
        case .state(let state):
            try await repository.saveEngineState(mode.encode(state), generation: generation)
        }
    }

    private func saveCheckpoint(_ state: Data, generation: SyncGeneration) async throws(KnotError) {
        try checkFence(generation)
        guard try await repository.question() == nil else { return }
        let current = SyncCheckpoint(try await repository.engineState(generation: generation))
        try checkFence(generation)
        try await repository.saveEngineState(current.mode.encode(state), generation: generation)
    }

    private func bindAccount(
        _ destination: SyncDestination, for id: UUID, generation: SyncGeneration
    ) async throws(KnotError) -> SyncGeneration {
        try await advanceFence(for: id) { [repository] () throws(KnotError) in
            try await repository.transitionAccount(
                destination.account, environment: destination.environment, generation: generation)
        }
    }

    private func observe(
        _ observation: StreamObservation, for id: UUID, generation: SyncGeneration
    ) async throws(KnotError) -> SyncGeneration {
        try check(id, generation)
        return try await advanceFence(for: id) { [repository] () throws(KnotError) in
            switch observation {
            case .present(let identity):
                try await repository.observeZone(identity, generation: generation)
            case .missing(let loss):
                try await repository.observeZone(nil, loss: loss, generation: generation)
            }
        }
    }

    private func advanceFence(
        for id: UUID, change: @escaping @Sendable () async throws(KnotError) -> SyncGeneration
    ) async throws(KnotError) -> SyncGeneration {
        guard run == id, fenceChange == nil else { throw .cancelled }
        let task = Task {
            do {
                let next = try await change()
                if self.run == id {
                    self.generation = next
                    self.fenceChange = nil
                }
                return next
            } catch {
                if self.run == id { self.fenceChange = nil }
                throw error
            }
        }
        fenceChange = task
        let result = await task.result
        guard run == id else { throw .cancelled }
        switch result {
        case .success(let next): return next
        case .failure(let error): throw error as? KnotError ?? .unexpected
        }
    }

    @discardableResult
    private func publishIdleOrPause(
        for id: UUID, failure: KnotError? = nil, repeatQuestion: Bool = false
    ) async throws(KnotError) -> SyncQuestion? {
        while run == id {
            let revision = questionRevision
            let diagnostics = try await repository.diagnostics()
            let persisted = try await repository.question()
            let question: SyncQuestion? = if case .largeDelete = persisted { nil } else { persisted }
            let oversizedOpaque =
                if diagnostics.recordTooLarge > 0 {
                    try await repository.hasOversizeOpaqueRecords()
                } else {
                    false
                }
            guard run == id else { return nil }
            guard revision == questionRevision else { continue }
            let status: SyncStatus
            if let question {
                status = .paused(question)
            } else if let failure, failure.code == KnotError.syncTransient.code {
                status = .waiting(until: failure.context.retryAt)
            } else if let failure, failure.code != KnotError.cancelled.code {
                status = .failed(failure.code)
            } else if oversizedOpaque {
                status = .paused(.recordTooLarge(count: diagnostics.recordTooLarge))
            } else if diagnostics.recordTooLarge > 0 {
                status = .failed(KnotError.syncLimitExceeded.code)
            } else {
                status = .idle(lastSuccess: diagnostics.lastSyncAt)
            }
            updates.publish(status, repeatCurrent: question != nil && repeatQuestion, diagnostics: diagnostics)
            return question
        }
        return nil
    }

    private func check(_ id: UUID, _ expected: SyncGeneration) throws(KnotError) {
        try checkOwnership(id, expected)
        guard pauseWork == nil else { throw .cancelled }
    }

    private func checkOwnership(_ id: UUID, _ expected: SyncGeneration) throws(KnotError) {
        guard run == id, !Task.isCancelled, fenceChange == nil, generation == expected else { throw .cancelled }
    }

    func checkFence(_ expected: SyncGeneration) throws(KnotError) {
        guard let run else { throw .cancelled }
        try check(run, expected)
    }
}

/// Store fetch requirements beside the transport checkpoint until a fetch settles.
private struct SyncCheckpoint {
    private static let prefix = Data("Knot.Fetch.679f20b4-1837-4a8e-9716-265aa2e5e784\u{0}".utf8)
    private static let legacyConsent = Data("Knot.Consent.679f20b4-1837-4a8e-9716-265aa2e5e784\u{0}".utf8)

    enum Mode: Equatable {
        case ordinary
        case inventory
        case consent(Date)

        func encode(_ token: Data) -> Data {
            switch self {
            case .ordinary: return token
            case .inventory: return prefix + [0] + token
            case .consent(let date):
                var timestamp = date.timeIntervalSinceReferenceDate.bitPattern.bigEndian
                return prefix + [1] + withUnsafeBytes(of: &timestamp) { Data($0) } + token
            }
        }
    }

    let token: Data?
    let mode: Mode

    init(_ state: Data?) {
        if let state, state.starts(with: Self.prefix) {
            let payload = state.dropFirst(Self.prefix.count)
            let bytes = MemoryLayout<UInt64>.size
            if payload.first == 1, payload.count > bytes + 1 {
                let timestamp = payload.dropFirst().withUnsafeBytes { $0.loadUnaligned(as: UInt64.self) }
                mode = .consent(Date(timeIntervalSinceReferenceDate: Double(bitPattern: UInt64(bigEndian: timestamp))))
                token = Data(payload.dropFirst(bytes + 1))
            } else {
                mode = .inventory
                token = payload.count > 1 ? Data(payload.dropFirst()) : nil
            }
        } else if let state, state.starts(with: Self.legacyConsent) {
            // Older consent has no age and cannot exempt a replica from inventory.
            mode = .inventory
            token = Data(state.dropFirst(Self.legacyConsent.count))
        } else {
            mode = .ordinary
            token = state
        }
    }
}
