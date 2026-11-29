import Foundation
import KnotCore
import KnotStore

actor SyncCore: SyncEngine {
    let repository: SyncRepository
    let transport: any SyncTransport
    private let clock: any WallClock
    private let updates = SyncStatusUpdates()
    private let beginRun: @Sendable () async throws(KnotError) -> SyncGeneration
    private let endRun: @Sendable (SyncGeneration) async throws(KnotError) -> Void
    private let joiningStartup: (@Sendable () async -> Void)?

    private var run: UUID?
    private var ready = false
    private var questionRevision = 0
    private(set) var generation: SyncGeneration?
    private var fenceChange: Task<SyncGeneration, any Error>?
    private var startup: Task<Void, Never>?
    private var startupFailure: KnotError?
    var isStarting: Bool { startup != nil }
    private var stopping: (id: UUID, task: Task<Void, Never>)?
    private var operation: Task<KnotError?, Never>?

    init(
        repository: SyncRepository, transport: any SyncTransport, clock: any WallClock,
        beginRun: (@Sendable () async throws(KnotError) -> SyncGeneration)? = nil,
        endRun: (@Sendable (SyncGeneration) async throws(KnotError) -> Void)? = nil,
        joiningStartup: (@Sendable () async -> Void)? = nil
    ) {
        self.repository = repository
        self.transport = transport
        self.clock = clock
        self.beginRun = beginRun ?? { () throws(KnotError) in try await repository.beginRun() }
        self.endRun = endRun ?? { (generation) throws(KnotError) in try await repository.stop(generation) }
        self.joiningStartup = joiningStartup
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
        do {
            let fence = try await advanceFence(for: id, change: beginRun)
            if try await repository.question() == .restoredStore, let destination = try await transport.destination() {
                try check(id, fence)
                _ = try await bindAccount(destination, for: id, generation: fence)
            }
            try await publishIdleOrPause(for: id)
            if run == id { ready = true }
        } catch {
            guard run == id else { return }
            if let generation { try? await endRun(generation) }
            guard run == id else { return }
            updates.publish(.failed(error.code))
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
        generation = nil
        updates.publish(.off)

        let task = Task { [endRun] in
            // An account or zone transition may have advanced the store's fence while
            // stop was entering. Invalidate that fence before cancelling transport work.
            await predecessor?.value
            let latest = (try? await pendingFence?.value) ?? previous
            if let latest { try? await endRun(latest) }
            active?.cancel()
            if self.stopping?.id == id { self.stopping = nil }
        }
        stopping = (id, task)
        await task.value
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
        guard let id = run, ready, generation != nil, fenceChange == nil else { return }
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
        guard let id = run, let generation, fenceChange == nil else { return }
        do {
            guard try await repository.question() == question, run == id, self.generation == generation else { return }
            guard answer == .upload else { return }
            guard let destination = try await transport.destination() else { return }
            try check(id, generation)
            var fence = try await bindAccount(destination, for: id, generation: generation)
            // The same question name can be raised again for a different account.
            // Refresh the prompt, but consume consent only against the original fence.
            guard fence == generation else {
                try await publishIdleOrPause(for: id, repeatQuestion: true)
                return
            }
            guard try await repository.question() == question else { return }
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
        guard let id = run, self.generation == generation, fenceChange == nil else { return }
        let fence: SyncGeneration
        switch question {
        case .accountChanged, .environmentChanged, .signedOut:
            // Fence the old send as soon as the event arrives, even when the
            // account event precedes the transport's authentication snapshot.
            fence = try await advanceFence(for: id, change: beginRun)
        default:
            fence = generation
        }
        try await repository.setQuestion(question, generation: fence)
        questionRevision += 1
        try await publishIdleOrPause(for: id)
    }

    private func synchronize(_ id: UUID) async -> KnotError? {
        do {
            guard let initial = generation else { return nil }
            let question = try await repository.question()
            // Sign-in can return while its persisted question is on screen.
            guard question == nil || question == .signedOut else { return nil }
            try check(id, initial)
            let destination = try await transport.destination()
            try check(id, initial)
            if let destination {
                let account = try await bindAccount(destination, for: id, generation: initial)
                try await sync(destination, for: id, generation: account)
            } else {
                let signedOut = try await advanceFence(for: id) { [repository] () throws(KnotError) in
                    // The store retains the signed environment across sign-out.
                    try await repository.transitionAccount(nil, environment: .development, generation: initial)
                }
                try await repository.setQuestion(.signedOut, generation: signedOut)
            }
            try await publishIdleOrPause(for: id)
            return nil
        } catch {
            guard run == id else { return nil }
            let question = try? await publishIdleOrPause(for: id, failure: error)
            guard run == id else { return nil }
            return question != nil && error.code == KnotError.cancelled.code ? nil : error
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
            if let recovery = try await fetchAndSend(scope, for: id, generation: fence) {
                // The store requests inventory for an acknowledged record that
                // disappeared. An opaque collision also needs fresh tokens to
                // see a record that may predate the incremental checkpoint.
                if let repeated = try await fetchAndSend(
                    scope, for: id, generation: fence, forceInventory: recovery == .opaqueConflict)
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
        try await fetch(scope, for: id, generation: generation, forceInventory: forceInventory)
        guard try await repository.question() == nil else { return nil }
        let pending = try await repository.diagnostics().pending
        try check(id, generation)
        updates.publish(.sending(remaining: pending))
        return try await send(scope, generation: generation)
    }

    private func fetch(
        _ scope: StreamScope, for id: UUID, generation: SyncGeneration, forceInventory: Bool
    ) async throws(KnotError) {
        let savedState = try await repository.engineState(generation: generation)
        let stale = try await repository.needsInventory(at: clock.now(), generation: generation)
        let inventory = forceInventory || savedState == nil || stale
        let fetch = try await repository.beginFetch(
            fullInventory: inventory, restartInventory: inventory, generation: generation)
        try check(id, generation)
        try await transport.fetch(WireFetch(scope: scope, state: inventory ? nil : savedState)) {
            (event) throws(KnotError) in
            try await self.receive(event, fetch: fetch, scope: scope, for: id, generation: generation)
        }

        // Only a successfully completed fetch of this same zone may settle deletions.
        let observed = try await transport.observeStream(in: scope.destination)
        guard observed == .present(scope.identity) else { throw .syncZoneMissing }
        try check(id, generation)
        _ = try await repository.settleFetch(
            fetch, everyZoneSucceeded: true, opaqueInventoryZones: inventory ? [WireZone.stream.rawValue] : [],
            generation: generation)
    }

    private func receive(
        _ event: WireFetchEvent, fetch: UUID, scope: StreamScope, for id: UUID, generation: SyncGeneration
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
        case .state(let state):
            try await repository.saveEngineState(state, generation: generation)
        }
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
        let task = Task { try await change() }
        fenceChange = task
        let result = await task.result
        guard run == id else { throw .cancelled }
        fenceChange = nil
        switch result {
        case .success(let next):
            generation = next
            return next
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
            let question = try await repository.question()
            guard run == id else { return nil }
            guard revision == questionRevision else { continue }
            if let question {
                updates.publish(.paused(question), repeatCurrent: repeatQuestion)
            } else if let failure, failure.code == KnotError.syncTransient.code {
                updates.publish(.waiting(until: failure.context.retryAt))
            } else if let failure, failure.code != KnotError.cancelled.code {
                updates.publish(.failed(failure.code))
            } else if diagnostics.recordTooLarge > 0 {
                updates.publish(.failed(KnotError.syncLimitExceeded.code))
            } else {
                updates.publish(.idle(lastSuccess: diagnostics.lastSyncAt))
            }
            return question
        }
        return nil
    }

    private func check(_ id: UUID, _ expected: SyncGeneration) throws(KnotError) {
        guard run == id else { throw .cancelled }
        try checkFence(expected)
    }

    func checkFence(_ expected: SyncGeneration) throws(KnotError) {
        guard !Task.isCancelled, fenceChange == nil, generation == expected else { throw .cancelled }
    }
}
