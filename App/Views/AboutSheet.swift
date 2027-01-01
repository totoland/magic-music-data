import NeonCueKit
import SwiftUI

/// Version, privacy policy, support and credits. App Review guideline 5.1.1(i) asks for the privacy
/// policy inside the app as well as on the store page, so the text is here in full and works
/// offline. The web links appear once their addresses are set in `App/Info.plist`.
struct AboutSheet: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("Version", value: AppInfo.version)
                    if let url = AppInfo.supportURL {
                        Link(destination: url) { Label("Support", systemImage: "questionmark.circle") }
                    }
                    if let url = AppInfo.privacyURL {
                        Link(destination: url) { Label("Privacy policy on the web", systemImage: "hand.raised") }
                    }
                }
                Section("Privacy") {
                    ForEach(PrivacyText.points, id: \.title) { point in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(point.title).fontWeight(.semibold)
                            Text(point.text).font(.callout).foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 2)
                    }
                }
                Section("Your music") {
                    Text("Import only audio you own or are licensed to use and perform.")
                        .font(.callout)
                }
            }
            .formStyle(.grouped)
            .navigationTitle("About MIXZA")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        .frame(minWidth: 460, minHeight: 480)
        .preferredColorScheme(.dark)
    }
}

/// Title-bar button on iPad. Off while a song plays, so a stray tap can't cover the cue pads.
struct AboutButton: View {
    @Environment(ShowController.self) private var show
    @Environment(UIState.self) private var ui

    var body: some View {
        Button { ui.isAboutPresented = true } label: {
            Image(systemName: "info.circle")
                .font(.system(size: 16, weight: .medium))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(Neon.muted)
        .disabled(show.isPlaying)
        .opacity(show.isPlaying ? 0.35 : 1)
        .accessibilityLabel("About, privacy and support")
    }
}

enum AppInfo {
    static var version: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "–"
        let build = info?["CFBundleVersion"] as? String ?? "–"
        return "\(short) (\(build))"
    }

    static var privacyURL: URL? { webURL("MIXZAPrivacyURL") }
    static var supportURL: URL? { webURL("MIXZASupportURL") }

    /// nil while the Info.plist value is still empty.
    private static func webURL(_ key: String) -> URL? {
        guard let text = Bundle.main.object(forInfoDictionaryKey: key) as? String, text.hasPrefix("https://") else { return nil }
        return URL(string: text)
    }
}

/// Short form of docs/privacy-policy.md. Change both together.
private enum PrivacyText {
    static let points: [(title: String, text: String)] = [
        ("Nothing is collected",
         "MIXZA has no accounts, analytics, advertising or tracking. We don't receive your songs, stems, cue points, setlists or settings."),
        ("Everything stays on this device",
         "Your audio, stems, cues and setlists are stored inside the app. Removing a song deletes its files; deleting the app deletes everything."),
        ("Network use",
         "MIXZA goes online only when you import from a link you paste. It then downloads that file straight from the address you gave, and that service's own privacy policy applies."),
    ]
}
