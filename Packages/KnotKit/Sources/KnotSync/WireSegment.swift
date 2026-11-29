import Foundation
import KnotCore
import KnotStore

extension WireReader {
    mutating func segment(_ name: String) throws(KnotError) -> SyncValue {
        guard let id = SegmentID(name), case .reference(let note) = fields.removeValue(forKey: "note"),
            note.zone == WireZone.stream.rawValue, note.action == 0, let noteID = NoteID(note.name)
        else { throw .syncFinal }
        let start = try date("startedAt")
        let kind = try string("kind")
        let origin = try string("origin")
        let textOrigin = try string("textOrigin")
        let state = try string("state")
        let noteGeneration = try int("noteGeneration") ?? 0
        let ownerGeneration = try int("ownerGeneration") ?? 0
        let piece = try int("piece") ?? 0
        guard noteGeneration >= 0, ownerGeneration >= 0, piece >= 0 else { throw .syncFinal }
        let transcription = try transcription()
        let recognition = try recognition()
        var segment = try Segment(
            id: id, noteID: noteID, kind: SegmentKind(rawValue: required(kind)), noteGeneration: Int(noteGeneration),
            origin: SegmentOrigin(rawValue: required(origin)), startedAt: required(start),
            endedAt: date("endedAt"), text: string("text", encrypted: true) ?? "",
            textOrigin: TextOrigin(rawValue: required(textOrigin)),
            rawTranscript: string("rawTranscript", encrypted: true),
            transcription: transcription, cleanup: string("cleanupOSBuild").map(CleanupProvenance.init),
            processingOwner: self.id("processingOwner", DeviceID.init), ownerGeneration: Int(ownerGeneration),
            state: SegmentState(rawValue: required(state)), assetID: self.id("assetID", AssetID.init),
            duration: duration(), conflictOf: self.id("conflictOf", SegmentID.init), deletedAt: date("deletedAt"),
            piece: Int(piece), pieceOf: self.id("pieceOf", SegmentID.init))
        guard !segment.state.isCapturing else { throw .syncFinal }
        segment.recognition = recognition
        let ending = try string("recordingEnding")
        if segment.carriesRecordingEnding {
            segment.recordingEnding = ending.map(RecordingEndReason.init(rawValue:))
        }
        return .segment(segment, assetUpload: try string("assetUpload").map(AssetUpload.init(rawValue:)))
    }

    private mutating func transcription() throws(KnotError) -> TranscriptionProvenance? {
        guard fields["transcriptionEngine"] != nil, fields["transcriptionLocale"] != nil,
            fields["transcriptionOSBuild"] != nil
        else { return nil }
        let engine = try string("transcriptionEngine")
        let locale = try string("transcriptionLocale")
        let osBuild = try string("transcriptionOSBuild")
        return try TranscriptionProvenance(
            engine: required(engine), locale: required(locale), osBuild: required(osBuild))
    }

    private mutating func recognition() throws(KnotError) -> RecognitionProvenance? {
        guard let field = fields["recognitionEngineVersion"], case .string(let raw) = field,
            let version = Int(raw), fields["recognitionLanguage"] != nil, fields["recognitionOSBuild"] != nil
        else { return nil }
        fields.removeValue(forKey: "recognitionEngineVersion")
        let language = try string("recognitionLanguage")
        let osBuild = try string("recognitionOSBuild")
        return try RecognitionProvenance(
            engineVersion: version, language: required(language), osBuild: required(osBuild))
    }

    private mutating func duration() throws(KnotError) -> Duration? {
        guard let value = try string("duration") else { return nil }
        let parts = value.split(separator: ",", omittingEmptySubsequences: false)
        guard parts.count == 2, let seconds = Int64(parts[0]), let attoseconds = Int64(parts[1]),
            (-999_999_999_999_999_999...999_999_999_999_999_999).contains(attoseconds)
        else { throw .syncFinal }
        return Duration(secondsComponent: seconds, attosecondsComponent: attoseconds)
    }
}

extension Dictionary where Key == String, Value == WireField {
    mutating func write(_ segment: Segment, upload: AssetUpload?) throws(KnotError) {
        guard !segment.state.isCapturing else { throw .syncFinal }
        self["note"] = .reference(.note(segment.noteID))
        self["noteGeneration"] = .int(Int64(segment.noteGeneration))
        self["ownerGeneration"] = .int(Int64(segment.ownerGeneration))
        self["piece"] = .int(Int64(segment.piece))
        self["text"] = .encryptedString(segment.text)
        self["rawTranscript"] = segment.rawTranscript.map(WireField.encryptedString)
        self["startedAt"] = .date(segment.startedAt)
        self["endedAt"] = segment.endedAt.map(WireField.date)
        self["deletedAt"] = segment.deletedAt.map(WireField.date)
        self["kind"] = .string(segment.kind.rawValue)
        self["origin"] = .string(segment.origin.rawValue)
        self["textOrigin"] = .string(segment.textOrigin.rawValue)
        self["state"] = .string(segment.state.rawValue)
        self["processingOwner"] = segment.processingOwner.map { .string($0.description) }
        self["assetID"] = segment.assetID.map { .string($0.description) }
        self["assetUpload"] = upload.map { .string($0.rawValue) }
        self["conflictOf"] = segment.conflictOf.map { .string($0.description) }
        self["pieceOf"] = segment.pieceOf.map { .string($0.description) }
        if let transcription = segment.transcription {
            self["transcriptionEngine"] = .string(transcription.engine)
            self["transcriptionLocale"] = .string(transcription.locale)
            self["transcriptionOSBuild"] = .string(transcription.osBuild)
        }
        self["cleanupOSBuild"] = segment.cleanup.map { .string($0.osBuild) }
        if let recognition = segment.recognition {
            self["recognitionEngineVersion"] = .string(String(recognition.engineVersion))
            self["recognitionLanguage"] = .string(recognition.language)
            self["recognitionOSBuild"] = .string(recognition.osBuild)
        }
        self["duration"] = segment.duration.map {
            let (seconds, attoseconds) = $0.components
            return .string("\(seconds),\(attoseconds)")
        }
        self["recordingEnding"] =
            segment.carriesRecordingEnding ? segment.recordingEnding.map { .string($0.rawValue) } : nil
    }
}

extension Segment {
    fileprivate var carriesRecordingEnding: Bool { kind == .voice && piece == 0 && conflictOf == nil }
}
