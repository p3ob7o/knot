import Foundation
import KnotCore
import KnotStore
import Synchronization

extension SyncCore {
    enum SendRecovery {
        case unknownItem
        case opaqueConflict

        var error: KnotError {
            switch self {
            case .unknownItem: .syncUnknownItem
            case .opaqueConflict: .syncServerRecordChanged
            }
        }
    }

    private struct Outgoing: Sendable {
        enum Source: Sendable {
            case known(SyncPendingRecord)
            case opaque(SyncOpaqueRecord)
        }

        let source: Source
        let change: WireChange

        init(_ pending: SyncPendingRecord) throws(KnotError) {
            source = .known(pending)
            if let value = pending.value {
                change = .save(
                    try WireRecord(value, systemFields: pending.systemFields, opaqueFields: pending.opaqueFields))
            } else {
                change = .delete(WireAddress(pending.key), systemFields: pending.systemFields)
            }
        }

        init(_ pending: SyncOpaqueRecord) throws(KnotError) {
            source = .opaque(pending)
            change = .save(try WireRecord(opaque: pending))
        }
    }

    func send(_ scope: StreamScope, generation: SyncGeneration) async throws(KnotError) -> SendRecovery? {
        let send = try await repository.beginSend(generation: generation)
        let recovery: SendRecovery?
        do throws(KnotError) {
            recovery = try await sendPending(in: scope, send: send, generation: generation)
        } catch {
            try? await repository.endSend(send, generation: generation)
            throw error
        }
        try await repository.endSend(send, generation: generation)
        return recovery
    }

    private func sendPending(
        in scope: StreamScope, send: UUID, generation: SyncGeneration
    ) async throws(KnotError) -> SendRecovery? {
        do throws(KnotError) {
            while true {
                try checkFence(generation)
                let isolated = Mutex<SyncPendingRecord?>(nil)
                let pending = try await repository.nextPendingRecords(
                    send: send, generation: generation, requirePublishedAttachment: prepareAttachments != nil,
                    didIsolate: { records in isolated.withLock { $0 = records } },
                    select: { candidate in
                        guard let outgoing = try? Outgoing(candidate) else { return .skip }
                        switch outgoing.change {
                        case .delete: return .include(fieldBytes: 0)
                        case .save(let record):
                            return record.recordBytes > WireRecord.recordLimit
                                ? .recordTooLarge : .include(fieldBytes: record.fieldBytes)
                        }
                    })
                try checkFence(generation)
                if let record = isolated.withLock({ $0 }) { reportOversize(record) }
                if pending.isEmpty { break }
                var batch: [Outgoing] = []
                for entry in pending { batch.append(try Outgoing(entry)) }
                try await sendBatch(batch, in: scope, send: send, generation: generation)
            }
        } catch  where error.code == KnotError.syncUnknownItem.code {
            return .unknownItem
        }
        do throws(KnotError) {
            try await sendOpaque(in: scope, send: send, generation: generation)
        } catch  where error.code == KnotError.syncUnknownItem.code {
            return .unknownItem
        } catch  where error.code == KnotError.syncServerRecordChanged.code {
            // A previously used account can already have this record even when
            // the retained local payload has no system fields for that account.
            return .opaqueConflict
        }
        return nil
    }

    private func sendOpaque(in scope: StreamScope, send: UUID, generation: SyncGeneration) async throws(KnotError) {
        let byteBudget = 1_500_000
        var cursor: SyncOpaqueKey?
        var missing = Set(oversizedOpaque.keys)
        while true {
            try checkFence(generation)
            let page = try await repository.pendingOpaqueRecords(send: send, generation: generation, after: cursor)
            try checkFence(generation)
            guard let last = page.last else {
                for key in missing { oversizedOpaque.removeValue(forKey: key) }
                return
            }
            var batch: [Outgoing] = []
            var bytes = 0
            for record in page where record.key.zoneName == WireZone.stream.rawValue {
                missing.remove(record.key)
                if let isolated = oversizedOpaque[record.key] {
                    if isolated == record.pendingVersion { continue }
                    oversizedOpaque.removeValue(forKey: record.key)
                }
                let outgoing = try Outgoing(record)
                let size = outgoing.change.fieldBytes
                if !batch.isEmpty && size > byteBudget - bytes {
                    try await sendBatch(batch, in: scope, send: send, generation: generation)
                    batch.removeAll(keepingCapacity: true)
                    bytes = 0
                }
                batch.append(outgoing)
                bytes += min(size, byteBudget - bytes)
            }
            if !batch.isEmpty {
                try await sendBatch(batch, in: scope, send: send, generation: generation)
            }
            cursor = last.key
        }
    }

    private func sendBatch(
        _ batch: [Outgoing], in scope: StreamScope, send: UUID, generation: SyncGeneration
    ) async throws(KnotError) {
        try checkFence(generation)
        guard try await repository.question() == nil else { throw KnotError.cancelled }
        try checkFence(generation)
        let response: [WireAddress: WireSendResult]
        do throws(KnotError) {
            response = try await transport.send(batch.map(\.change), in: scope)
        } catch {
            if error.code == KnotError.syncUnknownItem.code {
                try checkFence(generation)
                let rejected = batch.compactMap { outgoing -> SyncSentRecord? in
                    // An operation error cannot acknowledge a particular tagless delete.
                    guard case .known(let record) = outgoing.source,
                        record.value != nil || record.systemFields != nil
                    else { return nil }
                    return SyncSentRecord(record, outcome: .unknownItem)
                }
                if !rejected.isEmpty {
                    try await repository.recordSentBatch(rejected, send: send, generation: generation)
                }
                // Opaque and unacknowledged records cannot set inventory evidence in the store.
                try await requireInventory(generation: generation)
            } else if error.code == KnotError.syncLimitExceeded.code {
                try checkFence(generation)
                try await split(batch, in: scope, send: send, generation: generation)
                return
            }
            throw error
        }
        try checkFence(generation)
        var sent: [SyncSentRecord] = []
        var limited: [Outgoing] = []
        var failure: KnotError?
        for outgoing in batch {
            switch (outgoing.source, response[outgoing.change.address]) {
            case (.known(let record), .saved(let fields, let date)) where record.value != nil:
                sent.append(SyncSentRecord(record, outcome: .saved(systemFields: fields, serverDate: date)))
            case (.known(let record), .deleted(let date)) where record.value == nil:
                sent.append(SyncSentRecord(record, outcome: .deleted(serverDate: date)))
            case (.known(let record), .rejected(let error)) where error.code == KnotError.syncUnknownItem.code:
                sent.append(SyncSentRecord(record, outcome: .unknownItem))
                failure = failure ?? error
            case (.opaque(let record), .saved(let fields, let date)):
                try checkFence(generation)
                try await repository.acknowledgeOpaqueSave(
                    record, systemFields: fields, serverDate: date, send: send, generation: generation)
            case (_, .rejected(let error)) where error.code == KnotError.syncLimitExceeded.code:
                limited.append(outgoing)
            case (_, .rejected(let error)): failure = failure ?? error
            default: failure = failure ?? .syncFinal
            }
        }
        try await repository.recordSentBatch(sent, send: send, generation: generation)
        if let failure { throw failure }
        if limited.count == batch.count {
            try await split(batch, in: scope, send: send, generation: generation)
        } else if !limited.isEmpty {
            try await sendBatch(limited, in: scope, send: send, generation: generation)
        }
    }

    private func split(
        _ batch: [Outgoing], in scope: StreamScope, send: UUID, generation: SyncGeneration
    ) async throws(KnotError) {
        if batch.count == 1 {
            try checkFence(generation)
            switch batch[0].source {
            case .known(let record):
                try await isolate(record, generation: generation)
            case .opaque(let record):
                try await repository.isolateOversizeOpaque(record, generation: generation)
                oversizedOpaque[record.key] = record.pendingVersion
            }
            return
        }
        let middle = batch.count / 2
        try await sendBatch(Array(batch[..<middle]), in: scope, send: send, generation: generation)
        try await sendBatch(Array(batch[middle...]), in: scope, send: send, generation: generation)
    }

    private func isolate(_ record: SyncPendingRecord, generation: SyncGeneration) async throws(KnotError) {
        try await repository.isolateOversize(record, generation: generation)
        try checkFence(generation)
        reportOversize(record)
    }

    private func reportOversize(_ record: SyncPendingRecord) {
        let context: ErrorContext
        switch record.value {
        case .note(let note): context = .init(noteID: note.id)
        case .segment(let segment, _): context = .init(noteID: segment.noteID, segmentID: segment.id)
        default: context = .empty
        }
        if recentOversize?.context.noteID == nil { recentOversize = .syncLimitExceeded.with(context) }
    }
}

extension WireChange {
    fileprivate var fieldBytes: Int {
        switch self {
        case .save(let record): record.fieldBytes
        case .delete: 0
        }
    }
}
