import NeonCueKit
import SwiftUI

/// Paste a YouTube (Mac), Dropbox, Google Drive or direct audio link → download → normal import.
struct LinkImportSheet: View {
    @Environment(ShowController.self) private var show
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @FocusState private var focused: Bool

    private var parsed: Result<AudioLink, AudioLink.ParseError>? {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        do { return .success(try AudioLink.parse(text)) } catch { return .failure(error) }
    }

    private var link: AudioLink? {
        if case .success(let link) = parsed { return link }
        return nil
    }

    private var isDownloading: Bool { show.linkImportProgress != nil }

    private var canImport: Bool {
        guard let link, !isDownloading else { return false }
        return !link.isYouTube || show.supportsYouTubeImport
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack {
                        TextField("Paste a link", text: $text, prompt: Text("https://…"))
                            .textContentType(.URL)
                            .autocorrectionDisabled()
                            #if os(iOS)
                            .textInputAutocapitalization(.never)
                            .keyboardType(.URL)
                            #endif
                            .focused($focused)
                            .onSubmit(start)
                            .disabled(isDownloading)
                        PasteButton(payloadType: String.self) { strings in
                            if let first = strings.first { text = first }
                        }
                        .labelStyle(.iconOnly)
                        .disabled(isDownloading)
                    }
                    detection
                } header: {
                    Text("Link")
                } footer: {
                    Text(supportedText)
                }

                if link?.isYouTube == true {
                    Section {
                        if show.supportsYouTubeImport {
                            Label("Only import audio you own or are licensed to use, such as your band's own uploads. "
                                  + "YouTube's terms don't allow downloading other people's videos.",
                                  systemImage: "exclamationmark.triangle.fill")
                                .foregroundStyle(Neon.magenta)
                        } else {
                            Label(videoSiteText, systemImage: "xmark.octagon.fill")
                                .foregroundStyle(Neon.magenta)
                        }
                    }
                }

                if case .file(_, let source) = link, source == .googleDrive {
                    Section {
                        Text("The file must be shared as \u{201C}Anyone with the link\u{201D}.")
                            .foregroundStyle(.secondary)
                    }
                }

                if let progress = show.linkImportProgress {
                    Section {
                        HStack(spacing: 12) {
                            if progress >= 0 {
                                ProgressView(value: progress).tint(Neon.cyan)
                            } else {
                                ProgressView().controlSize(.small)
                                Spacer()
                            }
                            Button("Cancel", role: .cancel) { show.cancelLinkImport() }
                        }
                        Text(show.status).font(.mono(11)).foregroundStyle(Neon.cyan)
                    }
                } else if show.status.hasPrefix("DOWNLOAD FAILED") || show.status.hasPrefix("LINK /") {
                    Section {
                        Text(show.status).font(.mono(11)).foregroundStyle(Neon.magenta)
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Import from Link")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") {
                        show.cancelLinkImport()
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Import", action: start).disabled(!canImport)
                }
            }
        }
        .frame(minWidth: 480, minHeight: 360)
        .preferredColorScheme(.dark)
        .onAppear { focused = true }
    }

    @ViewBuilder
    private var detection: some View {
        switch parsed {
        case .success(let link):
            if !link.isYouTube || show.supportsYouTubeImport {
                LabeledContent("Source") { Chip(text: link.sourceLabel) }
            }
        case .failure(.youtubeNeedsVideo):
            Text(show.supportsYouTubeImport ? "Paste one video, not a playlist or channel." : videoSiteText)
                .foregroundStyle(Neon.magenta)
        case .failure:
            Text("Not a web link.").foregroundStyle(Neon.magenta)
        case nil:
            EmptyView()
        }
    }

    private var supportedText: String {
        show.supportsYouTubeImport
            ? "YouTube video, Dropbox, Google Drive, or a direct link to an audio file. The audio is copied into the app, so the show stays offline."
            : "Your own Dropbox or Google Drive file, or a direct link to an audio file. The audio is copied into the app, so the show stays offline. "
              + "Only import audio you own or are licensed to use."
    }

    /// Store builds have no video-site import, and say so without naming one (guideline 5.2.3).
    private var videoSiteText: String {
        "Links to video sites aren't supported. Use a link to an audio file you own or are licensed to use."
    }

    private func start() {
        guard canImport else { return }
        let pasted = text
        Task {
            if await show.importFromLink(pasted) { dismiss() }
        }
    }
}
