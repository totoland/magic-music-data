import AVFoundation
import Foundation

/// File-based library: `library.json` + copied audio files + cached waveform peaks.
///
/// Audio is copied into the app container on import so a show never depends on an
/// external drive or a stale security-scoped bookmark.
public struct LibraryStore: Sendable {
    public let root: URL

    public init(root: URL) {
        self.root = root
    }

    /// `Application Support/NeonCue` inside the app container.
    public static func defaultRoot() throws -> URL {
        let base = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                               appropriateFor: nil, create: true)
        return base.appending(path: "NeonCue", directoryHint: .isDirectory)
    }

    public var audioDirectory: URL { root.appending(path: "Audio", directoryHint: .isDirectory) }
    public var peaksDirectory: URL { root.appending(path: "Peaks", directoryHint: .isDirectory) }
    public var libraryURL: URL { root.appending(path: "library.json") }

    public func audioURL(for song: Song) -> URL {
        audioDirectory.appending(path: song.fileName)
    }

    /// `v2` = time-based resolution (`WaveformAnalyzer.peaksPerSecond`). Older fixed-1200 caches are
    /// ignored and removed, so they rebuild once at the new resolution.
    private func peaksURL(for id: UUID) -> URL {
        peaksDirectory.appending(path: "\(id.uuidString).v2.peaks")
    }

    private func legacyPeaksURL(for id: UUID) -> URL {
        peaksDirectory.appending(path: "\(id.uuidString).peaks")
    }

    // MARK: - Library document

    public func load() throws -> LibraryDocument {
        guard FileManager.default.fileExists(atPath: libraryURL.path) else { return LibraryDocument() }
        let data = try Data(contentsOf: libraryURL)
        return try JSONDecoder().decode(LibraryDocument.self, from: data)
    }

    public func save(_ document: LibraryDocument) throws {
        try ensureDirectories()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(document).write(to: libraryURL, options: .atomic)
    }

    // MARK: - Import / delete

    /// Copies the file into the library, reads its metadata and caches its waveform.
    /// Safe to call off the main thread.
    public func importAudio(from source: URL) throws -> Song {
        try ensureDirectories()
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }

        let id = UUID()
        let ext = source.pathExtension.isEmpty ? "audio" : source.pathExtension.lowercased()
        let fileName = "\(id.uuidString).\(ext)"
        let destination = audioDirectory.appending(path: fileName)
        try FileManager.default.copyItem(at: source, to: destination)

        do {
            let file = try AVAudioFile(forReading: destination)
            let duration = Double(file.length) / file.processingFormat.sampleRate
            let channels = file.fileFormat.channelCount
            let layout = channels == 1 ? "MONO" : channels == 2 ? "STEREO" : "\(channels) CH"
            let format = "\(ext.uppercased()) · \(layout)"

            let peaks = try WaveformAnalyzer.peaks(for: destination)
            try WaveformAnalyzer.encode(peaks).write(to: peaksURL(for: id), options: .atomic)

            var song = Song(
                id: id,
                title: Self.title(fromFileName: source.deletingPathExtension().lastPathComponent),
                fileName: fileName,
                duration: duration,
                formatDescription: format,
                cues: [Cue(name: "INTRO", time: 0)]
            )
            // Auto BPM + bar grid on import; low-confidence results are left for the user.
            if let tempo = try? TempoAnalyzer.analyze(url: destination),
               tempo.confidence >= TempoAnalyzer.minimumConfidence {
                song.apply(tempo)
            }
            return song
        } catch {
            try? FileManager.default.removeItem(at: destination)
            throw error
        }
    }

    /// A stem copied into the library, with its measured length for validation.
    public struct ImportedStem: Sendable {
        public var stem: Stem
        public var duration: TimeInterval
    }

    /// Copies one stem file into the library (named after its song) and reads its length.
    /// Safe to call off the main thread.
    public func importStem(from source: URL, songID: UUID) throws -> ImportedStem {
        try ensureDirectories()
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }

        let ext = source.pathExtension.isEmpty ? "audio" : source.pathExtension.lowercased()
        let fileName = "\(songID.uuidString)-stem-\(UUID().uuidString.prefix(8)).\(ext)"
        let destination = audioDirectory.appending(path: fileName)
        try FileManager.default.copyItem(at: source, to: destination)
        do {
            let file = try AVAudioFile(forReading: destination)
            let duration = Double(file.length) / file.processingFormat.sampleRate
            let stem = Stem(name: StemRules.name(fromFileName: source.lastPathComponent), fileName: fileName)
            return ImportedStem(stem: stem, duration: duration)
        } catch {
            try? FileManager.default.removeItem(at: destination)
            throw error
        }
    }

    public func audioURL(for stem: Stem) -> URL {
        audioDirectory.appending(path: stem.fileName)
    }

    public func deleteStemFiles(_ stems: [Stem]) {
        for stem in stems { try? FileManager.default.removeItem(at: audioURL(for: stem)) }
    }

    public func delete(_ song: Song) {
        deleteStemFiles(song.stems ?? [])
        try? FileManager.default.removeItem(at: audioURL(for: song))
        try? FileManager.default.removeItem(at: peaksURL(for: song.id))
        try? FileManager.default.removeItem(at: legacyPeaksURL(for: song.id))
    }

    // MARK: - Waveform cache

    public func cachedPeaks(for song: Song) -> [Float]? {
        guard let data = try? Data(contentsOf: peaksURL(for: song.id)), !data.isEmpty else {
            try? FileManager.default.removeItem(at: legacyPeaksURL(for: song.id))
            return nil
        }
        return WaveformAnalyzer.decode(data)
    }

    /// Returns cached peaks, rebuilding the cache if it is missing.
    public func peaks(for song: Song) throws -> [Float] {
        if let cached = cachedPeaks(for: song) { return cached }
        try ensureDirectories()
        let peaks = try WaveformAnalyzer.peaks(for: audioURL(for: song))
        try? WaveformAnalyzer.encode(peaks).write(to: peaksURL(for: song.id), options: .atomic)
        return peaks
    }

    // MARK: - Helpers

    private func ensureDirectories() throws {
        for dir in [root, audioDirectory, peaksDirectory] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
    }

    /// "night_runner-backing" → "Night Runner Backing"
    static func title(fromFileName name: String) -> String {
        let words = name
            .replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: "-", with: " ")
            .split(separator: " ")
        let cleaned = words.joined(separator: " ")
        return cleaned.isEmpty ? "Untitled" : cleaned.capitalized
    }
}
