import NeonCueKit
import SwiftUI

/// Audio output setup: device (Mac), where the click goes, click level.
struct OutputSettingsSheet: View {
    @Environment(ShowController.self) private var show
    @Environment(\.dismiss) private var dismiss
    #if os(macOS)
    @State private var devices: [AudioOutputDevice] = []
    #endif

    private var currentRoute: ClickRoute { show.settings.clickRoute ?? .withMusic }
    private var deviceChannels: Int { show.outputPlan.deviceChannels }

    var body: some View {
        NavigationStack {
            Form {
                if show.isPlaying {
                    Section {
                        Label("Stop playback to change outputs.", systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(Neon.magenta)
                    }
                }

                #if os(macOS)
                Section("Output device") {
                    Picker("Device", selection: Binding(
                        get: { show.settings.outputDeviceUID },
                        set: { show.setOutputDevice(uid: $0) }
                    )) {
                        Text("System default").tag(String?.none)
                        ForEach(devices) { device in
                            Text("\(device.name) — \(device.outputChannels) outs").tag(Optional(device.uid))
                        }
                    }
                    .disabled(show.isPlaying)
                    LabeledContent("Active", value: "\(show.outputName.capitalized) · \(deviceChannels) outputs")
                }
                #else
                Section("Output device") {
                    LabeledContent("Active", value: "\(show.outputName.capitalized) · \(deviceChannels) outputs")
                    Text("Connect a USB audio interface to get outputs 3–4 and up.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                #endif

                Section {
                    ForEach(OutputRouter.availableRoutes(deviceChannels: max(deviceChannels, 2)), id: \.self) { route in
                        RouteRow(route: route, isSelected: route == currentRoute,
                                 available: OutputRouter.plan(route: route, deviceChannels: deviceChannels).clickEnabled) {
                            show.setClickRoute(route)
                        }
                        .disabled(show.isPlaying)
                    }
                } header: {
                    Text("Click / count-in goes to")
                } footer: {
                    Text("If the chosen outputs disappear (interface unplugged), the click is muted — it never falls back into the PA mix.")
                }

                Section("Click level") {
                    Slider(value: Binding(
                        get: { Double(show.settings.clickVolume) },
                        set: { show.setClickVolume(Float($0)) }
                    ), in: 0...1) {
                        Text("Click level")
                    } minimumValueLabel: {
                        Image(systemName: "speaker.fill")
                    } maximumValueLabel: {
                        Image(systemName: "speaker.wave.3.fill")
                    }
                }

                Section {
                    LabeledContent("In effect", value: show.outputPlan.summary)
                    if let warning = show.outputPlan.warning {
                        Text(warning).foregroundStyle(Neon.magenta)
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Audio Output")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        .frame(minWidth: 460, minHeight: 520)
        .preferredColorScheme(.dark)
        .onAppear {
            show.outputsChanged()
            #if os(macOS)
            devices = AudioOutputInfo.outputDevices()
            #endif
        }
    }
}

private struct RouteRow: View {
    let route: ClickRoute
    let isSelected: Bool
    let available: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: isSelected ? "largecircle.fill.circle" : "circle")
                    .foregroundStyle(isSelected ? Neon.accent : .secondary)
                VStack(alignment: .leading, spacing: 3) {
                    Text(route.title).fontWeight(.semibold)
                    Text(detail).font(.footnote).foregroundStyle(.secondary)
                    if route == .withMusic {
                        Label("Audience hears the click on a PA", systemImage: "exclamationmark.triangle")
                            .font(.footnote).foregroundStyle(Neon.magenta)
                    }
                    if !available {
                        Text("Not available on this device").font(.footnote).foregroundStyle(Neon.magenta)
                    }
                }
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var detail: String {
        switch route {
        case .withMusic:
            "Rehearsal / headphones only."
        case .splitLeftRight:
            "Any 2-output interface: Out 1 (L) → PA in mono, Out 2 (R) → in-ear click."
        case .pair(let first):
            "Music stays on Out 1–2 → PA. Click on Out \(first)–\(first + 1) → in-ear / monitor."
        }
    }
}
