import Foundation
import KnotCore
import KnotStore

extension SyncCore {
    private struct Outgoing: Sendable {
        let pending: SyncPendingRecord
        let change: WireChange

        init(_ pending: SyncPendingRecord) throws(KnotError) {
            self.pending = pending
            if let value = pending.value {
                change = .save(
                    try WireRecord(value, systemFields: pending.systemFields, opaqueFields: pending.opaqueFields))
            } else {
                change = .delete(WireAddress(pending.key), systemFields: pending.systemFields)
            }
        }
    }

    func send(_ scope: StreamScope, generation: SyncGeneration) async throws(KnotError) {
        let send = try await repository.beginSend(generation: generation)
        do throws(KnotError) {
            while true {
                guard !Task.isCancelled, self.generation == generation else { throw KnotError.cancelled }
                let pending = try await repository.nextPendingRecords(send: send, generation: generation) { candidate in
                    guard let outgoing = try? Outgoing(candidate) else { return .skip }
                    switch outgoing.change {
                    case .delete: return .include(fieldBytes: 0)
                    case .save(let record):
                        return record.recordBytes > WireRecord.recordLimit
                            ? .recordTooLarge : .include(fieldBytes: record.fieldBytes)
                    }
                }
                if pending.isEmpty { break }
                var batch: [Outgoing] = []
                for entry in pending { batch.append(try Outgoing(entry)) }
                try await sendBatch(batch, in: scope, send: send, generation: generation)
            }
        } catch {
            try? await repository.endSend(send, generation: generation)
            throw error
        }
        try await repository.endSend(send, generation: generation)
    }

    private func sendBatch(
        _ batch: [Outgoing], in scope: StreamScope, send: UUID, generation: SyncGeneration
    ) async throws(KnotError) {
        guard !Task.isCancelled, self.generation == generation else { throw KnotError.cancelled }
        guard try await repository.question() == nil else { throw KnotError.cancelled }
        guard !Task.isCancelled, self.generation == generation else { throw KnotError.cancelled }
        let response: [WireAddress: WireSendResult]
        do throws(KnotError) {
            response = try await transport.send(batch.map(\.change), in: scope)
        } catch {
            guard error.code == KnotError.syncLimitExceeded.code else { throw error }
            try await split(batch, in: scope, send: send, generation: generation)
            return
        }
        guard !Task.isCancelled, self.generation == generation else { throw KnotError.cancelled }
        var sent: [SyncSentRecord] = []
        var limited: [Outgoing] = []
        var failure: KnotError?
        for outgoing in batch {
            switch response[outgoing.change.address] {
            case .saved(let fields, let date) where outgoing.pending.value != nil:
                sent.append(SyncSentRecord(outgoing.pending, outcome: .saved(systemFields: fields, serverDate: date)))
            case .deleted(let date) where outgoing.pending.value == nil:
                sent.append(SyncSentRecord(outgoing.pending, outcome: .deleted(serverDate: date)))
            case .rejected(let error) where error.code == KnotError.syncLimitExceeded.code:
                limited.append(outgoing)
            case .rejected(let error): failure = failure ?? error
            default: failure = failure ?? .syncFinal
            }
        }
        try await repository.recordSentBatch(sent, send: send, generation: generation)
        if let failure { throw failure }
        if !limited.isEmpty { try await split(limited, in: scope, send: send, generation: generation) }
    }

    private func split(
        _ batch: [Outgoing], in scope: StreamScope, send: UUID, generation: SyncGeneration
    ) async throws(KnotError) {
        if batch.count == 1 {
            try await repository.isolateOversize(batch[0].pending, generation: generation)
            return
        }
        let middle = batch.count / 2
        try await sendBatch(Array(batch[..<middle]), in: scope, send: send, generation: generation)
        try await sendBatch(Array(batch[middle...]), in: scope, send: send, generation: generation)
    }
}
