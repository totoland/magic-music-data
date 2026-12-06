// Generates synthetic backing tracks + a library.json for trying NEON//CUE without real audio.
//
// Usage:
//   swiftc -O scripts/seed-demo-library.swift -o build/seed-demo && build/seed-demo <library-root>
//
// <library-root> is the app's "Application Support/NeonCue" folder. For the sandboxed Mac app:
//   ~/Library/Containers/com.totoland.magicmusic/Data/Library/Application Support/NeonCue
// Quit the app first; this overwrites library.json.

import AVFoundation
import Foundation

struct Section { let name: String; let start: Double; let energy: Float }
struct DemoSong { let title: String; let bpm: Double; let key: String; let root: Float; let duration: Double; let sections: [Section] }

let sampleRate = 22_050.0

let songs: [DemoSong] = [
    DemoSong(title: "Night Runner", bpm: 128, key: "F♯m", root: 46.25, duration: 224, sections: [
        Section(name: "Intro", start: 0, energy: 0.35), Section(name: "Verse", start: 18, energy: 0.6),
        Section(name: "Chorus", start: 52, energy: 1.0), Section(name: "Bridge", start: 100, energy: 0.5),
        Section(name: "Solo", start: 130, energy: 0.9), Section(name: "Outro", start: 188, energy: 0.4)]),
    DemoSong(title: "Glass Hearts", bpm: 112, key: "Am", root: 55, duration: 238, sections: [
        Section(name: "Intro", start: 0, energy: 0.3), Section(name: "Verse", start: 17, energy: 0.55),
        Section(name: "Chorus", start: 60, energy: 1.0), Section(name: "Breakdown", start: 120, energy: 0.35),
        Section(name: "Chorus 2", start: 150, energy: 1.0), Section(name: "Outro", start: 205, energy: 0.4)]),
    DemoSong(title: "After Hours", bpm: 120, key: "Dm", root: 36.7, duration: 211, sections: [
        Section(name: "Intro", start: 0, energy: 0.4), Section(name: "Verse", start: 16, energy: 0.6),
        Section(name: "Chorus", start: 48, energy: 0.95), Section(name: "Outro", start: 176, energy: 0.45)]),
    DemoSong(title: "Electric Sky", bpm: 136, key: "Bm", root: 61.7, duration: 246, sections: [
        Section(name: "Intro", start: 0, energy: 0.3), Section(name: "Build", start: 14, energy: 0.65),
        Section(name: "Drop", start: 42, energy: 1.0), Section(name: "Bridge", start: 110, energy: 0.45),
        Section(name: "Drop 2", start: 140, energy: 1.0), Section(name: "Outro", start: 210, energy: 0.35)])
]

/// Parts of the synthetic arrangement; the full mix is their exact sum, so stems line up.
enum Part: String, CaseIterable { case drums, bass, keys }

/// Renders the full mix to `url`, and each part to `stemURLs[part]` when given.
func render(_ song: DemoSong, to url: URL, stemURLs: [Part: URL] = [:]) throws {
    let frames = AVAudioFrameCount(song.duration * sampleRate)
    let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2)!
    func makeBuffer() -> AVAudioPCMBuffer {
        let b = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        b.frameLength = frames
        return b
    }
    let buffer = makeBuffer()
    let left = buffer.floatChannelData![0], right = buffer.floatChannelData![1]
    let partBuffers = Dictionary(uniqueKeysWithValues: stemURLs.keys.map { ($0, makeBuffer()) })
    let beat = 60 / song.bpm
    var noise: UInt32 = 0x1234_5678
    var sectionIndex = 0

    for i in 0..<Int(frames) {
        let t = Double(i) / sampleRate
        while sectionIndex + 1 < song.sections.count && t >= song.sections[sectionIndex + 1].start { sectionIndex += 1 }
        let energy = song.sections[sectionIndex].energy
        let phase = t.truncatingRemainder(dividingBy: beat)
        let kick = Float(sin(2 * .pi * 55 * phase * (1 + 2 * exp(-phase * 30))) * exp(-phase * 9))
        noise = noise &* 1_664_525 &+ 1_013_904_223
        let white = Float(Int32(bitPattern: noise)) / Float(Int32.max)
        let off = (t + beat / 2).truncatingRemainder(dividingBy: beat)
        let hat = white * Float(exp(-off * 60)) * 0.35
        let bass = Float(sin(2 * .pi * Double(song.root) * t)) * 0.35
        let pad = Float(sin(2 * .pi * Double(song.root * 4) * t) + sin(2 * .pi * Double(song.root * 5.04) * t)) * 0.08
        let gain = energy * 0.7
        let drums = (kick * 0.6 + (energy > 0.5 ? hat : 0)) * gain
        let parts: [Part: (Float, Float)] = [
            .drums: (drums, drums * 0.97 + hat * 0.05),
            .bass: (bass * gain, bass * gain * 0.97),
            .keys: (pad * gain, pad * gain * 0.97)
        ]
        left[i] = parts.values.reduce(0) { $0 + $1.0 }
        right[i] = parts.values.reduce(0) { $0 + $1.1 }
        for (part, b) in partBuffers {
            b.floatChannelData![0][i] = parts[part]!.0
            b.floatChannelData![1][i] = parts[part]!.1
        }
    }

    func write(_ b: AVAudioPCMBuffer, _ to: URL) throws {
        let file = try AVAudioFile(forWriting: to, settings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: sampleRate, AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false
        ])
        try file.write(from: b)
    }
    try write(buffer, url)
    for (part, b) in partBuffers { try write(b, stemURLs[part]!) }
}

let args = CommandLine.arguments
guard args.count == 2 else {
    print("usage: seed-demo <library-root>"); exit(1)
}
let root = URL(fileURLWithPath: args[1], isDirectory: true)
let audioDir = root.appendingPathComponent("Audio", isDirectory: true)
try FileManager.default.createDirectory(at: audioDir, withIntermediateDirectories: true)
try? FileManager.default.removeItem(at: root.appendingPathComponent("Peaks"))

var entries: [[String: Any]] = []
for (index, song) in songs.enumerated() {
    let id = UUID()
    let fileName = "\(id.uuidString).wav"
    print("rendering \(song.title)…")
    // The first song also ships as stems (drums / bass / keys) to try the stem mixer.
    let stemNames: [Part: String] = index == 0
        ? Dictionary(uniqueKeysWithValues: Part.allCases.map { ($0, "\(id.uuidString)-stem-\($0.rawValue).wav") })
        : [:]
    try render(song, to: audioDir.appendingPathComponent(fileName),
               stemURLs: stemNames.mapValues { audioDir.appendingPathComponent($0) })
    let stems: [[String: Any]] = Part.allCases.compactMap { part in
        stemNames[part].map { ["id": UUID().uuidString, "name": part.rawValue.uppercased(), "fileName": $0, "isMuted": false] }
    }
    var entry: [String: Any] = [
        "id": id.uuidString, "title": song.title, "artist": "Neon District", "fileName": fileName,
        "duration": song.duration, "bpm": song.bpm, "key": song.key, "beatsPerBar": 4, "downbeatOffset": 0.0,
        "formatDescription": "WAV · STEREO",
        "cues": song.sections.map { ["id": UUID().uuidString, "name": $0.name.uppercased(), "time": $0.start] }
    ]
    if !stems.isEmpty { entry["stems"] = stems }
    entries.append(entry)
}
let doc: [String: Any] = ["version": 1, "setlistName": "Bangkok Nights", "songs": entries]
let data = try JSONSerialization.data(withJSONObject: doc, options: [.prettyPrinted, .sortedKeys])
try data.write(to: root.appendingPathComponent("library.json"))
print("seeded \(songs.count) songs into \(root.path)")
