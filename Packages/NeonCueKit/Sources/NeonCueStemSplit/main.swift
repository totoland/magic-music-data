// Splits one song with a converted stem model and prints how long it took.
//
//   swift run -c release NeonCueStemSplit ../../Models/Spleeter4.mlpackage song.wav out/
//   swift run -c release NeonCueStemSplit ../../Models/HTDemucs6s.mlpackage song.wav out/
//
// Spleeter or Demucs is chosen by the model's file name. --margin 0 --extension 0 makes Spleeter
// match Deezer's reference, for tools/coreml/check_spleeter.py. Peak memory: run under /usr/bin/time -l.
import AVFoundation
import CoreML
import Foundation
import NeonCueKit

func option(_ name: String) -> Int? {
    guard let i = CommandLine.arguments.firstIndex(of: name), i + 1 < CommandLine.arguments.count else { return nil }
    return Int(CommandLine.arguments[i + 1])
}

guard CommandLine.arguments.count >= 4 else {
    print("usage: NeonCueStemSplit <model.mlpackage|.mlmodelc> <audio file> <output folder> [--margin n] [--extension n] [--no-vocals]")
    exit(1)
}
let model = URL(filePath: CommandLine.arguments[1])
let input = URL(filePath: CommandLine.arguments[2])
let output = URL(filePath: CommandLine.arguments[3], directoryHint: .isDirectory)

let compiled = model.pathExtension == "mlmodelc" ? model : try await MLModel.compileModel(at: model)
let separator: any StemSeparating
if model.lastPathComponent.hasPrefix("HTDemucs") {
    separator = DemucsSeparator(network: CoreMLDemucsNetwork(modelURL: compiled))
} else {
    var spleeter = SpleeterSeparator(network: CoreMLSpleeterNetwork(modelURL: compiled))
    if let margin = option("--margin") { spleeter.margin = margin }
    if let bins = option("--extension") { spleeter.extensionBins = bins }
    separator = spleeter
}

let file = try AVAudioFile(forReading: input)
let seconds = Double(file.length) / file.processingFormat.sampleRate
let started = Date()
let stems = try separator.separate(input: input, into: output) { _ in }
let took = Date().timeIntervalSince(started)
print(String(format: "%@: %.1f s of audio in %.1f s (%.1fx real time)", model.lastPathComponent, seconds, took, seconds / took))
for stem in stems { print("  \(stem.path)") }

// --no-vocals: also writes the song minus its vocal stem, as muting VOCALS sounds in the app.
if CommandLine.arguments.contains("--no-vocals") {
    let parts = stems.filter { $0.lastPathComponent != "vocals.wav" }
    let files = try parts.map { try AVAudioFile(forReading: $0) }
    guard let first = files.first else { exit(1) }
    let target = output.appending(path: "no-vocals.wav")
    let writer = try AVAudioFile(forWriting: target, settings: first.fileFormat.settings)
    let chunk: AVAudioFrameCount = 65_536
    while first.framePosition < first.length {
        guard let sum = AVAudioPCMBuffer(pcmFormat: first.processingFormat, frameCapacity: chunk),
              let part = AVAudioPCMBuffer(pcmFormat: first.processingFormat, frameCapacity: chunk) else { break }
        try first.read(into: sum, frameCount: chunk)
        for file in files.dropFirst() {
            try file.read(into: part, frameCount: chunk)
            for ch in 0..<Int(sum.format.channelCount) {
                for i in 0..<Int(min(sum.frameLength, part.frameLength)) {
                    sum.floatChannelData![ch][i] += part.floatChannelData![ch][i]
                }
            }
        }
        try writer.write(from: sum)
    }
    print("  \(target.path)")
}
