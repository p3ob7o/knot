import KnotCore

/// The iPhone endpoint. Composition supplies the inbox and an ingest trigger which respects
/// launch recovery. It also asks for a fresh forecast when the phone's store or settings change.
public final class PhoneWatchLink: Sendable {
    private let transport: any LinkTransport
    private let delivery: AsyncStream<CaptureID>.Continuation
    private let ingestTask: Task<Void, Never>

    init(
        transport: any LinkTransport, locations: StoreLocations, layer: any FileLayer,
        ingest: @escaping @Sendable (CaptureID) async -> Void
    ) {
        self.transport = transport
        let receiver = WatchInboxReceiver(locations: locations, layer: layer)
        let (receipts, delivery) = AsyncStream.makeStream(of: CaptureID.self)
        self.delivery = delivery
        ingestTask = Task {
            for await capture in receipts {
                if Task.isCancelled { break }
                await ingest(capture)
            }
        }
        transport.setFileReceiver { [weak self] file in
            guard let self else { return nil }
            switch receiver.receive(file) {
            case .verified(let capture):
                self.transport.send(.acknowledgement(capture))
                delivery.yield(capture)
            case .kept(let capture):
                delivery.yield(capture)
            case .rejected:
                break
            }
            return nil
        }
    }

    deinit {
        delivery.finish()
        ingestTask.cancel()
    }

    /// Starts activation during the application delegate's launch callback.
    public func beginActivation() { transport.beginActivation() }

    /// Waits for activation, starting it if needed. The store can still be opening.
    public func activate() async {
        _ = await transport.activate()
    }

    /// Publishes an append forecast using the same read-only placement rule as the phone.
    /// The caller supplies its local source identity. The forecast itself contains no IDs.
    public func publishForecast(environment: AppEnvironment, source: SegmentOrigin) async throws(KnotError) {
        let request = AppendRequest(
            startedAt: environment.clock.now(), placement: .window, arrival: .late, source: source)
        let forecast = try await environment.notes.predictPlacementForecast(request, kind: .voice, surface: .watch)
        let window = forecast.appendWindow
        let end = forecast.closesAt?.addingTimeInterval(-window.length)
        try transport.updateContext(
            LinkContext(joinableCaptureEndedAt: end, window: window, heldOpenByCapture: forecast.heldOpenByCapture))
    }
}
