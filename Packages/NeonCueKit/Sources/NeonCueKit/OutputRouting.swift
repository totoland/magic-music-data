import Foundation

/// Where the metronome / count-in click goes.
public enum ClickRoute: Codable, Hashable, Sendable {
    /// Click mixed into the same outputs as the music (1–2). Audience hears it on a PA.
    case withMusic
    /// 2-channel trick: music summed to mono on output 1 (L → PA), click alone on output 2 (R → in-ear).
    case splitLeftRight
    /// Click on its own stereo pair starting at this 1-based output (3 → outputs 3–4). Music stays on 1–2.
    case pair(firstChannel: Int)

    public var title: String {
        switch self {
        case .withMusic: "With music (1–2)"
        case .splitLeftRight: "Split L/R — music L · click R"
        case .pair(let first): "Separate outputs \(first)–\(first + 1)"
        }
    }

    /// True when the click is kept out of the music outputs.
    public var isIsolated: Bool { self != .withMusic }
}

/// Concrete engine wiring for a route on a device with `deviceChannels` outputs.
///
/// Channel maps follow Core Audio's output convention: one entry per *device* channel,
/// holding the index of the engine (client) channel that feeds it, or -1 for silence.
public struct OutputPlan: Equatable, Sendable {
    public var musicChannels: Int
    public var musicMap: [Int]
    public var clickChannels: Int
    public var clickMap: [Int]
    /// False when an isolated route can't be honoured: the click is muted rather than leaked.
    public var clickEnabled: Bool
    public var deviceChannels: Int
    /// Short human summary for the footer, e.g. "MUSIC 1–2 · CLICK 3–4".
    public var summary: String
    /// Set when the requested route could not be applied.
    public var warning: String?
}

public enum OutputRouter {
    public static func plan(route: ClickRoute, deviceChannels rawChannels: Int) -> OutputPlan {
        let n = max(1, rawChannels)
        func map(_ assignments: [Int: Int]) -> [Int] {
            (0..<n).map { assignments[$0] ?? -1 }
        }

        // Mono device: everything shares the single output.
        if n == 1 {
            let isolatedRequested = route.isIsolated
            return OutputPlan(
                musicChannels: 1, musicMap: [0], clickChannels: 1, clickMap: [0],
                clickEnabled: !isolatedRequested, deviceChannels: 1,
                summary: isolatedRequested ? "MUSIC 1 · CLICK MUTED" : "MUSIC + CLICK 1",
                warning: isolatedRequested ? "MONO OUTPUT — CLICK MUTED TO KEEP IT OFF THE PA" : nil)
        }

        let musicStereo = map([0: 0, 1: 1])
        switch route {
        case .withMusic:
            return OutputPlan(musicChannels: 2, musicMap: musicStereo, clickChannels: 2, clickMap: musicStereo,
                              clickEnabled: true, deviceChannels: n,
                              summary: "MUSIC + CLICK 1–2", warning: nil)

        case .splitLeftRight:
            return OutputPlan(musicChannels: 1, musicMap: map([0: 0]), clickChannels: 1, clickMap: map([1: 0]),
                              clickEnabled: true, deviceChannels: n,
                              summary: "MUSIC 1 (MONO) · CLICK 2", warning: nil)

        case .pair(let first):
            let start = first - 1   // 0-based device channel
            guard first >= 3, start + 1 < n else {
                return OutputPlan(musicChannels: 2, musicMap: musicStereo, clickChannels: 2, clickMap: map([:]),
                                  clickEnabled: false, deviceChannels: n,
                                  summary: "MUSIC 1–2 · CLICK MUTED",
                                  warning: "OUTPUTS \(first)–\(first + 1) NOT AVAILABLE (\(n) OUTS) — CLICK MUTED")
            }
            return OutputPlan(musicChannels: 2, musicMap: musicStereo, clickChannels: 2,
                              clickMap: map([start: 0, start + 1: 1]),
                              clickEnabled: true, deviceChannels: n,
                              summary: "MUSIC 1–2 · CLICK \(first)–\(first + 1)", warning: nil)
        }
    }

    /// Routes worth offering for a device with `deviceChannels` outputs.
    public static func availableRoutes(deviceChannels: Int) -> [ClickRoute] {
        var routes: [ClickRoute] = [.withMusic]
        if deviceChannels >= 2 { routes.append(.splitLeftRight) }
        var first = 3
        while first + 1 <= deviceChannels {
            routes.append(.pair(firstChannel: first))
            first += 2
        }
        return routes
    }
}

/// Output configuration applied to the engine.
public struct OutputConfig: Equatable, Sendable {
    /// macOS Core Audio device UID; nil = system default output. Ignored on iPad (route follows the session).
    public var deviceUID: String?
    public var clickRoute: ClickRoute

    public init(deviceUID: String? = nil, clickRoute: ClickRoute = .withMusic) {
        self.deviceUID = deviceUID
        self.clickRoute = clickRoute
    }
}
