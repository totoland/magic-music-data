// Hardware check for click routing on a real audio interface (macOS).
//
//   swift run -c release NeonCueHardwareCheck                 # list devices
//   swift run -c release NeonCueHardwareCheck "Scarlett" 3    # device name contains "Scarlett", click → outs 3–4
//   swift run -c release NeonCueHardwareCheck "Scarlett" split
//
// Phases (listen on each output):
//   A  4 s  music only (220 Hz pulses)     → should be heard ONLY on music outs (1–2, or 1 for split)
//   B  4 s  click only (120 BPM)           → should be heard ONLY on click outs (3–4, or 2 for split)
//   C  8 s  count-in + music + click       → music on music outs, count-in + click on click outs
// Automated checks: channel maps read back from the hardware units match the plan, both engines
// sit on the same device, music holds during count-in and starts on time.

import AVFoundation
import Foundation
import NeonCueKit

@MainActor
func run() async throws -> Int32 {
    let args = CommandLine.arguments.dropFirst()
    let devices = AudioOutputInfo.outputDevices()
    print("Output devices:")
    for d in devices { print("  • \(d.name) — \(d.outputChannels) outs  [uid: \(d.uid)]") }
    guard let query = args.first else {
        print("\nUsage: NeonCueHardwareCheck \"<device name>\" <3|5|…|split>")
        return 0
    }
    guard let device = devices.first(where: { $0.name.localizedCaseInsensitiveContains(query) }) else {
        print("\n✘ No output device matching \"\(query)\""); return 1
    }
    let routeArg = args.dropFirst().first ?? "3"
    let route: ClickRoute = routeArg == "split" ? .splitLeftRight : .pair(firstChannel: Int(routeArg) ?? 3)

    // Test material.
    let dir = FileManager.default.temporaryDirectory.appending(path: "neoncue-hw-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let toneURL = dir.appending(path: "tone.wav"), silentURL = dir.appending(path: "silent.wav")
    try writeTone(to: toneURL, seconds: 20, audible: true)
    try writeTone(to: silentURL, seconds: 20, audible: false)

    let player = AudioEnginePlayer()
    player.outputConfig = OutputConfig(deviceUID: device.uid, clickRoute: route)
    let plan = player.outputPlan
    let diag = player.wiringDiagnostics
    print("\nRoute  : \(route.title)\nPlan   : \(plan.summary)\(plan.warning.map { "  ⚠ \($0)" } ?? "")")
    print(diag)

    var failures: [String] = []
    func check(_ ok: Bool, _ label: String) {
        print(ok ? "  ✔ \(label)" : "  ✘ \(label)")
        if !ok { failures.append(label) }
    }
    print("\nAutomated checks")
    check(diag.deviceName == device.name, "engine is on \(device.name)")
    check(diag.sameDevice, "music + click engines on the same device")
    check(diag.hardwareChannels == device.outputChannels, "hardware reports \(device.outputChannels) outs (got \(diag.hardwareChannels))")
    check(plan.clickEnabled, "route is available (click not muted)")
    check(diag.musicMap == plan.musicMap, "music channel map applied \(plan.musicMap)")
    check(diag.clickMap == plan.clickMap, "click channel map applied \(plan.clickMap)")
    check(diag.musicClientChannels == plan.musicChannels, "music engine is \(plan.musicChannels) ch")
    check(diag.clickClientChannels == plan.clickChannels, "click engine is \(plan.clickChannels) ch")

    let musicOuts = outputs(plan.musicMap), clickOuts = outputs(plan.clickMap)
    let grid = BarGrid(bpm: 120)

    print("\nListening test — music outs \(musicOuts), click outs \(clickOuts)")
    print("  A) MUSIC ONLY (4 s): expect pulses on \(musicOuts) only")
    try player.load(url: toneURL)
    player.clickPlan = ClickPlan(metronome: false, countIn: false, grid: grid, volume: 0.9)
    try player.play(countIn: false)
    try await Task.sleep(for: .seconds(4))
    player.stop()

    print("  B) CLICK ONLY (4 s): expect clicks on \(clickOuts) only")
    try player.load(url: silentURL)
    player.clickPlan = ClickPlan(metronome: true, countIn: false, grid: grid, volume: 0.9)
    try player.play(countIn: false)
    try await Task.sleep(for: .seconds(4))
    player.stop()

    print("  C) COUNT-IN + MUSIC + CLICK (8 s): 1-2-3-4 on \(clickOuts), then music on \(musicOuts) with click")
    try player.load(url: toneURL)
    player.clickPlan = ClickPlan(metronome: true, countIn: true, grid: grid, volume: 0.9)
    let started = Date()
    try player.play(countIn: true)
    try await Task.sleep(for: .milliseconds(1_000))
    check(player.currentTime == 0 && player.countInRemaining > 0.5, "music holds during count-in")
    while Date().timeIntervalSince(started) < 8 { try await Task.sleep(for: .milliseconds(100)) }
    let expected = Date().timeIntervalSince(started) - 2.03
    check(abs(player.currentTime - expected) < 0.15,
          String(format: "music started on the beat (%.2fs played, expected %.2fs)", player.currentTime, expected))
    player.stop()

    try? FileManager.default.removeItem(at: dir)
    print(failures.isEmpty ? "\nAUTOMATED: ALL PASS" : "\nAUTOMATED: \(failures.count) FAILED")
    return failures.isEmpty ? 0 : 2
}

/// 1-based device outputs that carry signal in a channel map.
func outputs(_ map: [Int]) -> String {
    let outs = map.enumerated().filter { $0.element >= 0 }.map { "\($0.offset + 1)" }
    return outs.isEmpty ? "none" : outs.joined(separator: "+")
}

/// 220 Hz pulse on every beat at 120 BPM (or silence), stereo 48 kHz.
func writeTone(to url: URL, seconds: Double, audible: Bool) throws {
    let rate = 48_000.0
    let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2)!
    let frames = AVAudioFrameCount(seconds * rate)
    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
    buffer.frameLength = frames
    if audible {
        for i in 0..<Int(frames) {
            let t = Double(i) / rate
            let phase = t.truncatingRemainder(dividingBy: 0.5)
            let v = Float(sin(2 * .pi * 220 * t) * exp(-phase * 6) * 0.4)
            buffer.floatChannelData![0][i] = v
            buffer.floatChannelData![1][i] = v
        }
    }
    let fileSettings: [String: Any] = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate,
                                       AVNumberOfChannelsKey: 2, AVLinearPCMBitDepthKey: 16,
                                       AVLinearPCMIsFloatKey: false]
    try AVAudioFile(forWriting: url, settings: fileSettings).write(from: buffer)
}

let code = try await run()
exit(code)
