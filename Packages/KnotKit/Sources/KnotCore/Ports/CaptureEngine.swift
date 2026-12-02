import Foundation

/// What a press of a recording control asks the engine to do.
public enum PressAction: String, Hashable, Sendable, Codable, CaseIterable {
    case toggle, start, stop
}

/// Begins, updates and ends captures of each kind, and says where each stands
/// (docs/architecture.md §5 and §6). One real implementation, in KnotCapture; no fake.
///
/// The engine passes the store only the placement that was asked for: the store decides
/// where a capture lands. The engine never waits for the store: a capture that begins
/// while the store is not open, is migrating, or has not answered within 100 ms goes to
/// `Inbox/` and stays on that path until it ends (§6, rule 6). So every call returns once
/// the content is durable on one path or the other, and a state says which.
public protocol CaptureEngine: Sendable {
    /// Begins a capture: a typed capture at its first keystroke, with that text; a recording,
    /// which returns once it is live; a drawing, at its first stroke. It returns once the
    /// capture has started, which is its first durable write (§6, rule 6).
    ///
    /// A begin that throws after it made a capture names that capture in `context.captureID`,
    /// and from then on the capture is the caller's: `update`, `end` and `discard` take it. The
    /// first `update` or `end` that reaches a drive, or the begin's retry or its store call
    /// answering late, does what the start would have done; a discard keeps nothing and ends
    /// nothing else. Three throws leave the caller no capture: a start that rule 15 refuses
    /// throws `segment_capture_open`, or `capture_blocked_by_recording` while a recording runs,
    /// about the open capture that refused it, which is not the caller's; a recording whose
    /// recorder did not start leaves nothing, and its ID answers `not_found`; a kind the engine
    /// does not take yet throws `port_unavailable` and names none.
    func begin(_ request: CaptureRequest) async throws(KnotError) -> CaptureState

    /// Saves the content of an open capture so far: a typed capture's text, or a drawing's
    /// data. A recording takes no update: its audio is the recorder's. Revisions are numbered in
    /// the order the engine takes the calls, so a surface sends its updates from one task, in
    /// order: two calls in flight at once would be numbered in whichever order they arrive.
    func update(_ capture: CaptureID, with content: CaptureUpdate) async throws(KnotError) -> CaptureState

    /// Ends an open capture: stops a recording, finishes a draft or a drawing. It returns once
    /// the final content is durable, so that the "saved" cue can follow. Content that is
    /// empty is discarded as empty.
    ///
    /// It saves the latest content the engine was given, also content whose save it answered
    /// with an error: a caller whose text changed since, or went back, sends it with `update`
    /// first. Rule 15's end of a capture does the same.
    func end(_ capture: CaptureID) async throws(KnotError) -> CaptureState

    /// Ends an open capture and keeps nothing: the accidental press of product spec §4.2.
    func discard(_ capture: CaptureID) async throws(KnotError) -> CaptureState

    /// The state of each capture each time it changes. Only `durableRevision` counts as
    /// acknowledged (§5): tests and the soak treat nothing else as saved. When the consumer
    /// goes away, its subscription ends; no capture is affected.
    ///
    /// A state that names a durable revision is an acknowledgement, whichever call or late store
    /// answer published it. After one, a start on the same surface is a capture of its own and
    /// never this one's retry, so no start replaces text that was acknowledged.
    func states() -> AsyncStream<CaptureState>

    /// The live view of an open recording, for the screen only: its levels, and its words so far
    /// from the transcriber's live path. Nothing in it is saved, acknowledged or logged, and none
    /// of it counts toward a durable revision. The stream ends when the capture ends, at once for
    /// a capture that is not an open recording of this engine, and when its consumer goes away,
    /// which affects nothing else. A slow consumer gets the newest values: older levels and older
    /// transcripts are dropped, since each transcript holds all the text so far.
    ///
    /// Live text starts with the first consumer, and never before. A consumer that comes later
    /// gets the words so far first, where the engine still has them. Levels flow whatever the
    /// text does. Whether live text goes on after the last consumer has gone is the engine's
    /// choice: a consumer relies on nothing about it.
    func live(_ capture: CaptureID) -> AsyncStream<LiveCaptureEvent>

    /// A press of a record control in this process: the record button, a recording intent, the
    /// Mac's hotkey, or a control's press handed over from another process. The engine decides
    /// it by `RecordingPressRule` against its own recordings, which are the truth here, and the
    /// saved state that `RecordingStateStore` holds, mapped by `SavedRecordingState.init(_:)`.
    /// A start begins `request` as `begin` does and throws as it throws. A stop ends or
    /// discards the recording, as `end` and `discard` do, and throws as they throw; `request`
    /// is used by a start only.
    ///
    /// A saved state with no recording here is an orphan: the new recording starts at once, and
    /// the orphan is recovered beside it, by launch recovery, which never touches the current
    /// launch. The start never waits for that recovery.
    ///
    /// The engine gives the cues that are the recorder's caller's: `saved` and `discarded`, and
    /// `couldNotStart` only when it could not call the recorder's `start`. A surface gives
    /// `couldNotStart` only when it could not call `press`. The Watch, which has no engine,
    /// applies the rule in its coordinator, through the same mapping.
    func press(_ press: Press, recording request: CaptureRequest) async throws(KnotError) -> RecordingPressOutcome

    /// A directional press is decided against the same in-process state as a toggle.
    /// A start is ignored while a recording is starting, live or stopping. A stop is
    /// ignored unless a recording is ready to stop. Ignored presses give no cue.
    func press(_ press: Press, recording request: CaptureRequest, action: PressAction) async throws(KnotError)
        -> RecordingPressOutcome
}

extension CaptureEngine {
    /// Unavailable until the engine implements it: a stream that ends at once.
    public func live(_ capture: CaptureID) -> AsyncStream<LiveCaptureEvent> { AsyncStream { $0.finish() } }

    public func press(_ press: Press, recording request: CaptureRequest) async throws(KnotError)
        -> RecordingPressOutcome
    {
        try await self.press(press, recording: request, action: .toggle)
    }

    /// Unavailable until the engine implements directional presses.
    public func press(_ press: Press, recording request: CaptureRequest, action: PressAction) async throws(KnotError)
        -> RecordingPressOutcome
    {
        throw KnotError.portUnavailable
    }
}

/// What a press of a record control did, as the engine decided it
/// (`CaptureEngine.press(_:recording:)`).
public enum RecordingPressOutcome: Hashable, Sendable {
    /// The press started a recording.
    case started(CaptureState)
    /// The press stopped the recording: kept, or discarded as an accidental press. The state's
    /// outcome says which.
    case stopped(CaptureState)
    /// The press did nothing because the recording state or press kind did not allow the action.
    case ignored
}

/// What the live view of an open recording shows (`CaptureEngine.live(_:)`).
public enum LiveCaptureEvent: Hashable, Sendable {
    /// One per buffer of input, as the recorder reports it; each from 0 to 1.
    case level(peak: Float, average: Float)
    /// The words so far.
    case transcript(LiveTranscript)
    /// Live text stopped, or never started, with the reason's code: speech is not ready, or not
    /// available here, or the live stream failed. Levels go on.
    case transcriptUnavailable(ErrorCode)
}

/// A capture someone starts.
public struct CaptureRequest: Hashable, Sendable {
    public var kind: SegmentKind
    public var surface: CaptureSurface
    /// What the user asked for: follow the window, a new note, or a named note.
    public var placement: CapturePlacement
    /// The note the surface showed, which an `Inbox/` manifest records.
    public var shownNote: NoteID?
    /// The text of a typed capture's first keystroke.
    public var text: String?

    public init(
        kind: SegmentKind, surface: CaptureSurface, placement: CapturePlacement = .window, shownNote: NoteID? = nil,
        text: String? = nil
    ) {
        self.kind = kind
        self.surface = surface
        self.placement = placement
        self.shownNote = shownNote
        self.text = text
    }
}

/// New content for an open capture.
public enum CaptureUpdate: Hashable, Sendable {
    /// The whole text of a typed capture so far.
    case text(String)
    /// The drawing data of an ink capture so far, saved at the end of every stroke.
    case drawing(Data)
}

/// Where a capture's content is durable.
public enum CapturePath: Hashable, Sendable {
    /// In the store, through `NoteStore`.
    case store
    /// In `Inbox/`, because the store path did not take the capture: the store did not answer
    /// in time, or it answered with an error. A capture reaches disk before anything else
    /// happens to it, so a refusal falls back as a slow answer does. The code is that error's,
    /// or `store_not_open`. Ingest stores the capture later, where its manifest says. This is
    /// what makes the strict `NoteStore.record` safe: a typed capture whose named note was
    /// deleted under it is refused with `note_deleted`, goes to `Inbox/`, and ingest gives it
    /// a new note.
    case inbox(ErrorCode)
}

/// Where one capture stands, as the engine publishes it.
public struct CaptureState: Hashable, Sendable {
    public var captureID: CaptureID
    public var kind: SegmentKind
    /// The note the capture is in, once the store has placed it; `nil` on the `Inbox/` path.
    public var noteID: NoteID?
    /// `open` while it is being made, then how it ended.
    public var outcome: CaptureOutcome
    public var path: CapturePath
    /// The revision of the content that is durably saved: a typed capture's checkpoint
    /// revision, or a recording's frames that survive a power cut. A drawing's saves are not
    /// in the contract yet: no operation of `NoteStore` makes the strokes of an open drawing
    /// durable, and they come with the ink types.
    public var durableRevision: Int64
    /// Voice only, and set only once the capture is no longer open: why its recording ended,
    /// when it did not end at its control (docs/product-spec.md §4.2 and §4.5). `nil` while the
    /// capture is open, for a recording stopped at its control or discarded, and for every other
    /// kind. A stored property with a default, so that no initialiser written before it changes.
    public var recordingEnding: RecordingEndReason? = nil
    /// Voice only, and set only while the capture is open and its recording is live: when the
    /// recording went live, by the engine's `WallClock`, so that a surface that did not start it
    /// can show how long it has run. `nil` before the recording is live, once the capture is no
    /// longer open, and for every other kind. A stored property with a default, as
    /// `recordingEnding` is.
    public var liveSince: Date? = nil
    /// The surface that started this recording, when the engine reports it.
    public var recordingSurface: CaptureSurface? = nil

    public init(
        captureID: CaptureID, kind: SegmentKind, noteID: NoteID?, outcome: CaptureOutcome, path: CapturePath,
        durableRevision: Int64, recordingEnding: RecordingEndReason? = nil, liveSince: Date? = nil,
        recordingSurface: CaptureSurface? = nil
    ) {
        self.captureID = captureID
        self.kind = kind
        self.noteID = noteID
        self.outcome = outcome
        self.path = path
        self.durableRevision = durableRevision
        self.recordingEnding = recordingEnding
        self.liveSince = liveSince
        self.recordingSurface = recordingSurface
    }
}
