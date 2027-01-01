import AVFoundation
import Foundation

/// A pasted link, classified for import.
public enum AudioLink: Equatable, Sendable {
    /// One YouTube video (playlists and channels are not imported).
    case youtube(videoID: String)
    /// A file download. Share links from Dropbox / Google Drive are rewritten to direct downloads.
    case file(URL, source: FileSource)

    public enum FileSource: String, Sendable {
        case link = "LINK"
        case dropbox = "DROPBOX"
        case googleDrive = "GOOGLE DRIVE"
    }

    public var sourceLabel: String {
        switch self {
        case .youtube: "YOUTUBE"
        case .file(_, let source): source.rawValue
        }
    }

    public var isYouTube: Bool {
        if case .youtube = self { return true }
        return false
    }

    /// The URL actually fetched.
    public var downloadURL: URL {
        switch self {
        case .youtube(let id): URL(string: "https://www.youtube.com/watch?v=\(id)")!
        case .file(let url, _): url
        }
    }

    public enum ParseError: Error, Equatable {
        case notALink
        /// A YouTube page that isn't one video (playlist, channel, search).
        case youtubeNeedsVideo
    }

    /// Accepts what people paste: full URLs, `www.` / bare-host links, surrounding whitespace.
    public static func parse(_ text: String) throws(ParseError) -> AudioLink {
        var trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.contains("://") { trimmed = "https://" + trimmed }
        guard let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let rawHost = components.host?.lowercased(), rawHost.contains("."), !rawHost.contains(" ") else {
            throw .notALink
        }
        let host = rawHost.hasPrefix("www.") ? String(rawHost.dropFirst(4)) : rawHost
        let path = components.path.split(separator: "/").map(String.init)
        let query = components.queryItems ?? []

        // YouTube
        if host == "youtu.be" {
            guard let id = path.first, isVideoID(id) else { throw .youtubeNeedsVideo }
            return .youtube(videoID: id)
        }
        if host == "youtube.com" || host.hasSuffix(".youtube.com") || host == "youtube-nocookie.com" {
            if let id = query.first(where: { $0.name == "v" })?.value, isVideoID(id) {
                return .youtube(videoID: id)
            }
            if path.count >= 2, ["shorts", "live", "embed", "v"].contains(path[0]), isVideoID(path[1]) {
                return .youtube(videoID: path[1])
            }
            throw .youtubeNeedsVideo
        }

        // Dropbox: dl=1 turns the preview page into the file.
        if host == "dropbox.com" || host.hasSuffix(".dropbox.com") {
            var direct = components
            direct.queryItems = query.filter { $0.name != "dl" } + [URLQueryItem(name: "dl", value: "1")]
            return .file(direct.url!, source: .dropbox)
        }

        // Google Drive: /file/d/<id>/view, open?id=<id>, uc?id=<id> → direct download.
        if host == "drive.google.com" || host == "docs.google.com" {
            var id: String?
            if let d = path.firstIndex(of: "d"), d + 1 < path.count { id = path[d + 1] }
            if id == nil { id = query.first(where: { $0.name == "id" })?.value }
            if let id, !id.isEmpty {
                var direct = URLComponents(string: "https://drive.usercontent.google.com/download")!
                direct.queryItems = [URLQueryItem(name: "id", value: id),
                                     URLQueryItem(name: "export", value: "download"),
                                     URLQueryItem(name: "confirm", value: "t")]
                return .file(direct.url!, source: .googleDrive)
            }
        }

        return .file(components.url!, source: .link)
    }

    private static func isVideoID(_ id: String) -> Bool {
        id.count == 11 && id.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
    }
}

public enum LinkImportError: LocalizedError, Equatable {
    case httpStatus(Int)
    case webPage
    case notAudio
    case youtubeUnavailable
    case youtubeFailed(String)

    public var errorDescription: String? {
        switch self {
        case .httpStatus(let code): "server answered \(code)"
        case .webPage: "link opens a web page, not an audio file (share it as a direct download)"
        case .notAudio: "downloaded file is not playable audio"
        case .youtubeUnavailable: "video sites aren't supported, use a link to an audio file"
        case .youtubeFailed(let message): message
        }
    }
}

/// Downloads a link into a folder and returns the audio file. `progress` gets 0…1 when the
/// size is known, nil while it isn't.
public protocol AudioLinkDownloading: Sendable {
    var supportsYouTube: Bool { get }
    func download(_ link: AudioLink, into directory: URL,
                  progress: @escaping @Sendable (Double?) -> Void) async throws -> URL
}

public struct AudioLinkDownloader: AudioLinkDownloading {
    /// nil = no YouTube in this build/platform (iPad, App Store builds).
    public var youtube: (any YouTubeAudioFetching)?
    public var session: URLSession

    public init(youtube: (any YouTubeAudioFetching)? = nil, session: URLSession = .shared) {
        self.youtube = youtube
        self.session = session
    }

    public var supportsYouTube: Bool { youtube != nil }

    public func download(_ link: AudioLink, into directory: URL,
                         progress: @escaping @Sendable (Double?) -> Void) async throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file: URL
        switch link {
        case .youtube(let id):
            guard let youtube else { throw LinkImportError.youtubeUnavailable }
            file = try await youtube.fetchAudio(videoID: id, into: directory, progress: progress)
        case .file(let url, _):
            file = try await downloadFile(url, into: directory, progress: progress)
        }
        // AVAudioFile is what the library import uses; reject anything it can't open now.
        guard (try? AVAudioFile(forReading: file)) != nil else { throw LinkImportError.notAudio }
        return file
    }

    private func downloadFile(_ url: URL, into directory: URL,
                              progress: @escaping @Sendable (Double?) -> Void) async throws -> URL {
        progress(nil)
        let (temp, response) = try await session.download(from: url, delegate: DownloadProgress(progress))
        defer { try? FileManager.default.removeItem(at: temp) }
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw LinkImportError.httpStatus(http.statusCode)
        }
        if let mime = response.mimeType?.lowercased(), mime.hasPrefix("text/html") {
            throw LinkImportError.webPage
        }
        let name = Self.fileName(suggested: response.suggestedFilename, url: url, mime: response.mimeType)
        let destination = directory.appending(path: name)
        try? FileManager.default.removeItem(at: destination)
        try FileManager.default.moveItem(at: temp, to: destination)
        progress(1)
        return destination
    }

    /// A safe file name with an extension AVFoundation can sniff.
    static func fileName(suggested: String?, url: URL, mime: String?) -> String {
        var name = (suggested?.isEmpty == false ? suggested! : url.lastPathComponent)
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
        if name.isEmpty || name == "/" || name == "download" { name = "Imported audio" }
        if (name as NSString).pathExtension.isEmpty {
            let ext: String = switch mime?.lowercased() {
            case "audio/mpeg", "audio/mp3": "mp3"
            case "audio/wav", "audio/x-wav", "audio/wave": "wav"
            case "audio/aiff", "audio/x-aiff": "aiff"
            case "audio/flac", "audio/x-flac": "flac"
            default: "m4a"
            }
            name += ".\(ext)"
        }
        return name
    }
}

private final class DownloadProgress: NSObject, URLSessionDownloadDelegate, Sendable {
    let report: @Sendable (Double?) -> Void
    init(_ report: @escaping @Sendable (Double?) -> Void) { self.report = report }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        report(totalBytesExpectedToWrite > 0 ? Double(totalBytesWritten) / Double(totalBytesExpectedToWrite) : nil)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {}
}

// MARK: - YouTube

public protocol YouTubeAudioFetching: Sendable {
    func fetchAudio(videoID: String, into directory: URL,
                    progress: @escaping @Sendable (Double?) -> Void) async throws -> URL
}

#if os(macOS)
/// Fetches a YouTube video's audio with yt-dlp bundled in the app (see scripts/fetch-yt-dlp.sh).
/// It's yt-dlp's PyInstaller folder build: the single-file build can't start in the App Sandbox.
/// Takes the m4a (AAC) stream as-is: AVFoundation plays it, so no ffmpeg and no re-encode.
public struct YTDLPAudioFetcher: YouTubeAudioFetching {
    public let executable: URL

    public init(executable: URL) {
        self.executable = executable
    }

    /// `Resources/yt-dlp/yt-dlp_macos` in the app bundle, when the build includes it.
    public static func bundled(in bundle: Bundle = .main) -> YTDLPAudioFetcher? {
        guard let folder = bundle.url(forResource: "yt-dlp", withExtension: nil) else { return nil }
        let url = folder.appending(path: "yt-dlp_macos")
        return FileManager.default.isExecutableFile(atPath: url.path) ? YTDLPAudioFetcher(executable: url) : nil
    }

    static let progressPrefix = "NEONCUE-PROGRESS "

    static func arguments(videoID: String, directory: URL) -> [String] {
        [
            "--no-playlist", "--no-warnings", "--no-mtime", "--newline", "--progress",
            "--format", "bestaudio[ext=m4a]/bestaudio[acodec^=mp4a]",
            "--output", directory.path + "/%(title).150B.%(ext)s",
            "--progress-template", "download:\(progressPrefix)%(progress.downloaded_bytes)s/%(progress.total_bytes,progress.total_bytes_estimate)s",
            "--print", "after_move:filepath",
            "https://www.youtube.com/watch?v=\(videoID)",
        ]
    }

    /// Parses `NEONCUE-PROGRESS 1234/5678` → 0.217…
    static func progress(fromLine line: String) -> Double?? {
        guard line.hasPrefix(progressPrefix) else { return nil }
        let parts = line.dropFirst(progressPrefix.count).split(separator: "/")
        guard parts.count == 2, let done = Double(parts[0]), let total = Double(parts[1]), total > 0 else {
            return .some(nil)
        }
        return .some(min(1, done / total))
    }

    /// The last `ERROR:` line, shortened for the status bar.
    static func errorMessage(fromStderr text: String) -> String {
        let line = text.split(whereSeparator: \.isNewline).last { $0.hasPrefix("ERROR:") }.map(String.init)
            ?? text.split(whereSeparator: \.isNewline).last.map(String.init) ?? "yt-dlp failed"
        var message = line.replacingOccurrences(of: "ERROR: ", with: "")
        if let range = message.range(of: #"^\[youtube\] [A-Za-z0-9_-]{11}: "#, options: .regularExpression) {
            message.removeSubrange(range)
        }
        if message.contains("Requested format is not available") { return "no m4a audio stream for this video" }
        return String(message.prefix(120))
    }

    public func fetchAudio(videoID: String, into directory: URL,
                           progress: @escaping @Sendable (Double?) -> Void) async throws -> URL {
        progress(nil)
        let process = Process()
        process.executableURL = executable
        process.arguments = Self.arguments(videoID: videoID, directory: directory)
        process.currentDirectoryURL = directory
        let output = ProcessOutput()
        let stdout = Pipe(), stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr
        stdout.fileHandleForReading.readabilityHandler = { handle in
            for line in output.appendStdout(handle.availableData) {
                if let value = Self.progress(fromLine: line) { progress(value) }
            }
        }
        stderr.fileHandleForReading.readabilityHandler = { handle in output.appendStderr(handle.availableData) }

        let status: Int32 = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                process.terminationHandler = { continuation.resume(returning: $0.terminationStatus) }
                do { try process.run() } catch {
                    process.terminationHandler = nil
                    continuation.resume(throwing: LinkImportError.youtubeFailed("can't start yt-dlp: \(error.localizedDescription)"))
                }
            }
        } onCancel: {
            process.terminate()
        }
        stdout.fileHandleForReading.readabilityHandler = nil
        stderr.fileHandleForReading.readabilityHandler = nil
        output.appendStdout(stdout.fileHandleForReading.readDataToEndOfFile())
        output.appendStderr(stderr.fileHandleForReading.readDataToEndOfFile())

        try Task.checkCancellation()
        guard status == 0 else { throw LinkImportError.youtubeFailed(Self.errorMessage(fromStderr: output.stderr)) }
        guard let path = output.lines.last(where: { !$0.hasPrefix(Self.progressPrefix) && $0.hasPrefix("/") }),
              FileManager.default.fileExists(atPath: path) else {
            throw LinkImportError.youtubeFailed("yt-dlp finished without a file")
        }
        progress(1)
        return URL(filePath: path)
    }
}

/// Line-splits a child process's output from its pipe callbacks.
private final class ProcessOutput: @unchecked Sendable {
    private let lock = NSLock()
    private var pending = Data()
    private var stderrData = Data()
    private var collected: [String] = []

    @discardableResult
    func appendStdout(_ data: Data) -> [String] {
        lock.withLock {
            pending.append(data)
            var lines: [String] = []
            while let newline = pending.firstIndex(of: 0x0A) {
                let line = String(decoding: pending[pending.startIndex..<newline], as: UTF8.self)
                pending.removeSubrange(pending.startIndex...newline)
                let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { lines.append(trimmed) }
            }
            collected += lines
            return lines
        }
    }

    func appendStderr(_ data: Data) { lock.withLock { stderrData.append(data) } }

    var lines: [String] {
        lock.withLock {
            let rest = String(decoding: pending, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            return rest.isEmpty ? collected : collected + [rest]
        }
    }

    var stderr: String { lock.withLock { String(decoding: stderrData, as: UTF8.self) } }
}
#endif
