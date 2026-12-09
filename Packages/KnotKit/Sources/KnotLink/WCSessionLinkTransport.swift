import Foundation
import KnotCore

/// The ordered acknowledgements waiting for a session's activation callback.
struct PendingLinkMessages {
    enum Action: Equatable {
        case deliverNow
        case queued
        case droppedForWatchSwitch
    }

    private var messages: [LinkMessage] = []

    /// Routes an outbound message: delivers immediately when active, queues before initial
    /// activation, or drops during a Watch switch so an old Watch's ack is never sent to the
    /// newly paired Watch (the old Watch retries on reconnect).
    mutating func route(_ message: LinkMessage, session: LinkSessionState, switchingWatch: Bool) -> Action {
        if switchingWatch { return .droppedForWatchSwitch }
        guard !session.isActivated else { return .deliverNow }
        if !messages.contains(message) { messages.append(message) }
        return .queued
    }

    mutating func clear() {
        messages.removeAll()
    }

    mutating func drainIfActive(_ session: LinkSessionState) -> [LinkMessage] {
        guard session.isActivated else { return [] }
        defer { messages.removeAll() }
        return messages
    }

    /// Resolves the best available capture ID for receipt error logs, preferring the manifest.
    static func captureID(fromManifest manifest: Data, fallback envelope: CaptureID?) -> CaptureID? {
        do {
            return try CaptureManifest.decode(manifest).captureID
        } catch {
            return error.context.captureID ?? envelope
        }
    }
}

#if os(iOS) || os(watchOS)
    import Synchronization
    import WatchConnectivity

    /// The delegate reads the framework's objects on its serial queue. Only link values enter
    /// the event stream. The receiver copies a file durably before the delegate returns.
    final class WCSessionLinkTransport: NSObject, LinkTransport, WCSessionDelegate, Sendable {
        private struct State {
            var session = LinkSessionState.inactive
            var activating = false
            var switchingWatch = false
            var waiters: [CheckedContinuation<LinkSessionState, Never>] = []
            var pendingMessages = PendingLinkMessages()
            var context: LinkContext?
            var receive: (@Sendable (ReceivedFile) -> LinkMessage?)?

            mutating func requestActivation() -> Bool {
                guard !session.isActivated, !activating, !switchingWatch else { return false }
                activating = true
                return true
            }
        }

        private let storage = Mutex(State())
        private let log = KnotLog(.link)
        let events: AsyncStream<LinkEvent>
        private let continuation: AsyncStream<LinkEvent>.Continuation

        init(buffersEvents: Bool = true) {
            (events, continuation) = AsyncStream.makeStream(
                of: LinkEvent.self, bufferingPolicy: buffersEvents ? .unbounded : .bufferingNewest(0))
            super.init()
        }

        deinit { continuation.finish() }

        var state: LinkSessionState {
            var snapshot = storage.withLock { $0.session }
            if snapshot.isActivated {
                snapshot.hasContentPending = WCSession.default.hasContentPending
            }
            return snapshot
        }

        var receivedContext: LinkContext? { storage.withLock { $0.context } }

        func beginActivation() {
            let start = storage.withLock { $0.requestActivation() }
            if start { activateSession() }
        }

        func activate() async -> LinkSessionState {
            await withCheckedContinuation { waiter in
                let (ready, start) = storage.withLock { state -> (LinkSessionState?, Bool) in
                    if state.session.isActivated { return (state.session, false) }
                    state.waiters.append(waiter)
                    return (nil, state.requestActivation())
                }
                if let ready {
                    waiter.resume(returning: ready)
                } else if start {
                    activateSession()
                }
            }
        }

        private func activateSession() {
            let session = WCSession.default
            session.delegate = self
            session.activate()
        }

        func queueFile(_ url: URL, manifest: CaptureManifest, attempt: LinkAttempt) {
            let failure: LinkFailure
            if !state.isActivated {
                failure = .linkNotReady
            } else if let bytes = try? manifest.encoded() {
                WCSession.default.transferFile(
                    url,
                    metadata: [
                        "captureID": manifest.captureID.description,
                        "manifest": bytes,
                        "launch": attempt.launch.uuidString,
                        "attempt": attempt.number,
                        "queuedAt": attempt.queuedAt,
                    ])
                return
            } else {
                failure = .deliveryFailed
            }
            continuation.yield(.fileFinished(captureID: manifest.captureID, attempt: attempt, failure: failure))
        }

        func outstandingFiles() -> [OutstandingFile] {
            guard state.isActivated else { return [] }
            return WCSession.default.outstandingFileTransfers.compactMap { transfer in
                guard let (capture, attempt) = Self.identity(transfer.file.metadata) else { return nil }
                return OutstandingFile(
                    captureID: capture, attempt: attempt, fractionCompleted: transfer.progress.fractionCompleted,
                    isTransferring: transfer.isTransferring)
            }
        }

        func cancelFile(captureID: CaptureID, attempt: LinkAttempt) {
            guard state.isActivated else { return }
            for transfer in WCSession.default.outstandingFileTransfers {
                guard let (capture, queued) = Self.identity(transfer.file.metadata),
                    capture == captureID, (queued.launch, queued.number) == (attempt.launch, attempt.number)
                else { continue }
                transfer.cancel()
                continuation.yield(.fileCancelled(captureID: captureID, attempt: attempt))
                return
            }
        }

        func setFileReceiver(_ receive: @escaping @Sendable (ReceivedFile) -> LinkMessage?) {
            storage.withLock { $0.receive = receive }
        }

        func send(_ message: LinkMessage) {
            let action = storage.withLock { state in
                state.pendingMessages.route(message, session: state.session, switchingWatch: state.switchingWatch)
            }
            switch action {
            case .deliverNow:
                deliver(message, using: WCSession.default)
            case .queued:
                switch message {
                case .acknowledgement(let capture): log.capture(capture, "watch_ack_queued")
                }
            case .droppedForWatchSwitch:
                switch message {
                case .acknowledgement(let capture): log.capture(capture, "watch_ack_dropped_watch_switch")
                }
            }
        }

        private func deliver(_ message: LinkMessage, using session: WCSession) {
            switch message {
            case .acknowledgement(let capture):
                session.transferUserInfo(["captureID": capture.description])
                log.capture(capture, "watch_ack_sent")
            }
        }

        func updateContext(_ context: LinkContext) throws(KnotError) {
            guard state.isActivated else { throw KnotError.linkNotReady }
            do {
                try WCSession.default.updateApplicationContext(LinkPayload.context(context))
            } catch {
                switch Self.failure(error) {
                case .linkNotReady: throw KnotError.linkNotReady
                case .counterpartMissing: throw KnotError.counterpartMissing
                case .counterpartFull: throw KnotError.counterpartFull
                case .outboxFileMissing: throw KnotError.outboxFileMissing
                case .deliveryFailed: throw KnotError.deliveryFailed
                }
            }
        }

        func session(
            _ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState,
            error: (any Error)?
        ) {
            let active = activationState == .activated
            let snapshot = Self.snapshot(session, active: active)
            let context = active ? LinkPayload.context(session.receivedApplicationContext) : nil
            let (waiters, messages) = storage.withLock { state in
                state.session = snapshot
                state.activating = false
                state.context = context
                continuation.yield(.stateChanged(snapshot))
                if let context { continuation.yield(.context(context)) }
                let waiters = state.waiters
                state.waiters.removeAll()
                return (waiters, state.pendingMessages.drainIfActive(snapshot))
            }
            for waiter in waiters { waiter.resume(returning: snapshot) }
            for message in messages { deliver(message, using: session) }
        }

        func sessionReachabilityDidChange(_ session: WCSession) {
            refresh(session)
        }

        #if os(iOS)
            func sessionWatchStateDidChange(_ session: WCSession) { refresh(session) }

            func sessionDidBecomeInactive(_ session: WCSession) {
                storage.withLock { state in
                    state.switchingWatch = true
                    state.pendingMessages.clear()
                    markInactive(&state)
                }
            }

            func sessionDidDeactivate(_ session: WCSession) {
                let start = storage.withLock { state in
                    state.pendingMessages.clear()
                    markInactive(&state)
                    state.switchingWatch = false
                    return state.requestActivation()
                }
                if start { session.activate() }
            }

            private func markInactive(_ state: inout State) {
                state.context = nil
                guard state.session != .inactive else { return }
                state.session = .inactive
                continuation.yield(.stateChanged(.inactive))
            }

            func session(_ session: WCSession, didReceive file: WCSessionFile) {
                let metadata = file.metadata
                let capture = (metadata?["captureID"] as? String).flatMap(CaptureID.init)
                guard let bytes = metadata?["manifest"] as? Data, bytes.count <= Limits.manifestBytes else {
                    logReceipt(capture, "watch_file_missing_or_oversized_manifest", level: .error)
                    return
                }
                guard let receive = storage.withLock({ $0.receive }) else {
                    let resolved = PendingLinkMessages.captureID(fromManifest: bytes, fallback: capture)
                    logReceipt(resolved, "watch_file_missing_receiver", level: .error)
                    return
                }
                if let message = receive(ReceivedFile(url: file.fileURL, manifest: bytes, metadataCaptureID: capture)) {
                    send(message)
                }
                refresh(session)
            }

            private func logReceipt(_ capture: CaptureID?, _ event: StaticString, level: KnotLog.Level) {
                if let capture {
                    log.capture(capture, event, level: level)
                } else {
                    log.log(level, event)
                }
            }
        #else
            func sessionCompanionAppInstalledDidChange(_ session: WCSession) { refresh(session) }

            func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any]) {
                guard let raw = userInfo["captureID"] as? String, let capture = CaptureID(raw) else { return }
                continuation.yield(.message(.acknowledgement(capture)))
                refresh(session)
            }

            func session(_ session: WCSession, didReceiveApplicationContext applicationContext: [String: Any]) {
                guard let context = LinkPayload.context(applicationContext) else { return }
                storage.withLock { $0.context = context }
                continuation.yield(.context(context))
                refresh(session)
            }
        #endif

        func session(
            _ session: WCSession, didFinish fileTransfer: WCSessionFileTransfer, error: (any Error)?
        ) {
            guard let (capture, attempt) = Self.identity(fileTransfer.file.metadata) else { return }
            continuation.yield(.fileFinished(captureID: capture, attempt: attempt, failure: error.map(Self.failure)))
            refresh(session)
        }

        private func refresh(_ session: WCSession) {
            storage.withLock { state in
                let next = Self.snapshot(session, active: state.session.isActivated)
                guard next != state.session else { return }
                state.session = next
                continuation.yield(.stateChanged(next))
            }
        }

        private static func snapshot(_ session: WCSession, active: Bool) -> LinkSessionState {
            guard active else { return .inactive }
            #if os(iOS)
                let installed = session.isPaired && session.isWatchAppInstalled
            #else
                let installed = session.isCompanionAppInstalled
            #endif
            return LinkSessionState(
                isActivated: true, isReachable: session.isReachable, isCounterpartInstalled: installed,
                hasContentPending: session.hasContentPending)
        }

        private static func identity(_ metadata: [String: Any]?) -> (CaptureID, LinkAttempt)? {
            guard let metadata, let raw = metadata["captureID"] as? String, let capture = CaptureID(raw),
                let launchString = metadata["launch"] as? String, let launch = UUID(uuidString: launchString),
                let number = metadata["attempt"] as? Int, number > 0, let date = metadata["queuedAt"] as? Date
            else { return nil }
            return (capture, LinkAttempt(launch: launch, number: number, queuedAt: date))
        }

        private static func failure(_ error: any Error) -> LinkFailure {
            let error = error as NSError
            return LinkPayload.failure(domain: error.domain, watchDomain: WCErrorDomain, code: error.code)
        }
    }
#endif
