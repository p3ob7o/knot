import CloudKit
import Foundation
import KnotCore
import KnotStore

actor CloudTransport: SyncTransport {
    private struct Session {
        let scope: StreamScope
        let coordinator: EngineCoordinator
        let delegate: CloudEngineDelegate  // CKSyncEngine holds it weakly.
        let engine: CKSyncEngine
    }

    private let container: CKContainer
    let database: CKDatabase
    private let environment: SyncEnvironment
    private let repository: SyncRepository
    private let wake: @Sendable (SyncWakeCause) -> Void
    private let accountChanged: @Sendable (UUID, SyncQuestion) -> Void
    private var session: Session?
    private var lifetime = UUID()

    init(
        container: CKContainer, environment: SyncEnvironment, repository: SyncRepository,
        wake: @escaping @Sendable (SyncWakeCause) -> Void,
        accountChanged: @escaping @Sendable (UUID, SyncQuestion) -> Void
    ) {
        self.container = container
        database = container.privateCloudDatabase
        self.environment = environment
        self.repository = repository
        self.wake = wake
        self.accountChanged = accountChanged
    }

    func destination() async throws(KnotError) -> SyncDestination? {
        do {
            switch try await container.accountStatus() {
            case .available:
                let id = try await container.userRecordID()
                return SyncDestination(account: id.recordName, environment: environment)
            case .noAccount, .restricted: return nil
            case .couldNotDetermine, .temporarilyUnavailable: throw KnotError.syncTransient
            @unknown default: throw KnotError.syncTransient
            }
        } catch {
            throw CloudFailure.translate(error)
        }
    }

    func requireDestination(_ expected: SyncDestination) async throws(KnotError) {
        guard !Task.isCancelled else { throw .cancelled }
        let snapshot = try await destination()
        guard !Task.isCancelled else { throw .cancelled }
        guard snapshot == expected else {
            if let session { await session.coordinator.changedAccount(snapshot?.account) }
            throw snapshot == nil ? .syncTransient : .cancelled
        }
    }

    func observeStream(in destination: SyncDestination) async throws(KnotError) -> StreamObservation {
        try await requireDestination(destination)
        do {
            let address = WireAddress(.zoneIdentity, WireRecord.zoneIdentityName)
            let record = try await database.record(for: address.cloudID)
            try await requireDestination(destination)
            if let session, session.scope.destination == destination {
                await session.coordinator.clearReportedLoss()
            }
            return .present(try WireRecord(cloud: record).streamIdentity())
        } catch let error as CKError {
            switch error.code {
            case .zoneNotFound, .userDeletedZone, .unknownItem:
                try await requireDestination(destination)
                let direct = CloudFailure.zoneLoss(error)
                if direct == .deleted, let session, session.scope.destination == destination,
                    let reported = await session.coordinator.reportedLoss()
                {
                    return .missing(reported)
                }
                return .missing(direct)
            default:
                throw CloudFailure.translate(error)
            }
        } catch {
            throw CloudFailure.translate(error)
        }
    }

    func createStream(in destination: SyncDestination) async throws(KnotError) -> UUID {
        try await requireDestination(destination)
        let id = UUID()
        do {
            _ = try await database.save(CKRecordZone(zoneID: WireZone.stream.cloudID))
            try await requireDestination(destination)
            let record = try await database.save(WireRecord.identity(id).cloudRecord())
            try await requireDestination(destination)
            return try WireRecord(cloud: record).streamIdentity()
        } catch let error as CKError where error.code == .serverRecordChanged {
            if case .present(let winner) = try await observeStream(in: destination) { return winner }
            throw .syncZoneMissing
        } catch {
            throw CloudFailure.translate(error)
        }
    }

    func fetch(_ request: WireFetch, receive: @escaping EngineCoordinator.Receiver) async throws(KnotError) {
        let run = lifetime
        try await requireDestination(request.scope.destination)
        try ensureLifetime(run)
        let current = try await engine(for: request, run: run, receive: receive)
        try await refreshPending(current)
        var operationError: KnotError?
        do {
            try await current.engine.fetchChanges(.init(scope: .allExcluding([WireZone.attachments.cloudID])))
        } catch {
            operationError = CloudFailure.translate(error)
            if let error = error as? CKError {
                if operationError?.code == KnotError.syncZoneMissing.code {
                    await current.coordinator.reportedZoneLoss(
                        CloudFailure.zoneLoss(error), zone: WireZone.stream.cloudID)
                }
            }
        }
        do throws(KnotError) {
            try await current.coordinator.endFetch(operationError: operationError)
        } catch {
            // The engine may have advanced in memory beyond a failed local commit.
            // Rebuild from the checkpoint on the next fetch.
            if error.code != KnotError.syncZoneMissing.code, session?.engine === current.engine {
                await discard(current)
            }
            throw error
        }
        try ensureLifetime(run)
    }

    func send(_ changes: [WireChange], in scope: StreamScope) async throws(KnotError) -> [WireAddress: WireSendResult] {
        let run = lifetime
        try await requireDestination(scope.destination)
        try ensureLifetime(run)
        guard let current = session, current.scope.identity == scope.identity,
            current.scope.destination == scope.destination
        else { throw .cancelled }
        current.engine.state.hasPendingUntrackedChanges = try await current.coordinator.startSend(changes)
        var operationError: KnotError?
        do {
            try await current.engine.sendChanges(.init(scope: .zoneIDs([WireZone.stream.cloudID])))
        } catch {
            operationError = CloudFailure.translate(error)
            if let error = error as? CKError, operationError?.code == KnotError.syncZoneMissing.code {
                await current.coordinator.reportedZoneLoss(CloudFailure.zoneLoss(error), zone: WireZone.stream.cloudID)
            }
        }
        let result: [WireAddress: WireSendResult]
        do throws(KnotError) {
            result = try await current.coordinator.endSend(operationError: operationError)
        } catch {
            if error.code == KnotError.cancelled.code, session?.engine === current.engine {
                await discard(current)
            }
            throw error
        }
        try await requireDestination(scope.destination)
        try ensureLifetime(run)
        return result
    }

    func refreshPending() async {
        if let session { try? await refreshPending(session) }
    }

    private func refreshPending(_ session: Session) async throws(KnotError) {
        let hasChanges = try await session.coordinator.pendingWork()
        guard self.session?.engine === session.engine, !Task.isCancelled else { throw .cancelled }
        if session.engine.state.hasPendingUntrackedChanges != hasChanges {
            session.engine.state.hasPendingUntrackedChanges = hasChanges
        }
    }

    func stop() async {
        lifetime = UUID()
        if let session { await discard(session) }
    }

    func attachmentScope() async throws(KnotError) -> StreamScope {
        guard let session else { throw .syncTransient }
        try await session.coordinator.ensureValid()
        try await requireDestination(session.scope.destination)
        guard session.engine === self.session?.engine else { throw .cancelled }
        return session.scope
    }

    func isCurrent(_ epoch: UUID) -> Bool { session?.coordinator.epoch == epoch }

    func discardAccount(_ epoch: UUID) async {
        if let session, session.coordinator.epoch == epoch { await discard(session) }
    }

    private func discard(_ session: Session) async {
        // Detach synchronously so a reentrant start cannot inherit this engine.
        if self.session?.engine === session.engine { self.session = nil }
        await session.coordinator.invalidate()
        await session.engine.cancelOperations()
    }

    private func ensureLifetime(_ run: UUID) throws(KnotError) {
        guard lifetime == run, !Task.isCancelled else { throw .cancelled }
    }

    private func engine(
        for request: WireFetch, run: UUID, receive: @escaping EngineCoordinator.Receiver
    ) async throws(KnotError) -> Session {
        if let session {
            if request.state != nil, session.scope.identity == request.scope.identity,
                session.scope.destination == request.scope.destination
            {
                try await session.coordinator.ensureValid()
                if await !session.coordinator.needsReplay() {
                    try await session.coordinator.startFetch(
                        inventory: false, checkpoint: request.checkpoint, receive: receive)
                    return session
                }
            }
            await discard(session)
            try ensureLifetime(run)
        }
        let state: CKSyncEngine.State.Serialization?
        do {
            state = try request.state.map { try JSONDecoder().decode(CKSyncEngine.State.Serialization.self, from: $0) }
        } catch {
            throw .syncUnknownItem
        }
        let coordinator = EngineCoordinator(
            epoch: UUID(), expectedAccount: request.scope.destination.account,
            pendingCount: { [repository] () throws(KnotError) in try await repository.sendableWorkCount() },
            wake: wake, accountChanged: accountChanged)
        // Install the receiver before construction. A scheduled fetch may coalesce
        // with the explicit request as soon as the engine is initialized.
        try await coordinator.startFetch(
            inventory: request.state == nil, checkpoint: request.checkpoint, receive: receive)
        try ensureLifetime(run)
        let delegate = CloudEngineDelegate(coordinator)
        let configuration = CKSyncEngine.Configuration(
            database: database, stateSerialization: state, delegate: delegate)
        let next = Session(
            scope: request.scope, coordinator: coordinator, delegate: delegate, engine: CKSyncEngine(configuration))
        session = next
        return next
    }
}
