import NeonCueKit
import SwiftUI
import UniformTypeIdentifiers

struct RootView: View {
    @Environment(ShowController.self) private var show
    @Environment(UIState.self) private var ui

    var body: some View {
        @Bindable var ui = ui
        layout
            .background(Neon.background)
            .foregroundStyle(Neon.text)
            .fileImporter(isPresented: $ui.isImporterPresented,
                          allowedContentTypes: [.audio],
                          allowsMultipleSelection: true) { result in
                if case .success(let urls) = result {
                    Task { await show.importFiles(urls) }
                }
            }
            .sheet(isPresented: Binding(
                get: { ui.editingSongID != nil },
                set: { if !$0 { ui.editingSongID = nil } }
            )) {
                if let id = ui.editingSongID, let song = show.library.songs.first(where: { $0.id == id }) {
                    SongEditor(song: song)
                }
            }
            .sheet(isPresented: $ui.isSetlistPresented) { SetlistSheet() }
            .sheet(isPresented: $ui.isOutputSheetPresented) { OutputSettingsSheet() }
            .sheet(isPresented: $ui.isLinkSheetPresented) { LinkImportSheet() }
            .fileExporter(isPresented: $ui.isMixExporterPresented,
                          document: ui.exportedMix,
                          contentType: .mpeg4Audio,
                          defaultFilename: ui.exportedMix?.file.lastPathComponent) { result in
                guard let mix = ui.exportedMix else { return }
                ui.exportedMix = nil
                switch result {
                case .success(let url): show.discardExport(mix.file, savedAs: url.lastPathComponent)
                case .failure: show.discardExport(mix.file, savedAs: nil)
                }
            }
            // The document-based exporter has no cancel callback: if the panel closed and the
            // completion didn't claim the mix shortly after, the save was cancelled.
            .onChange(of: ui.isMixExporterPresented) { _, presented in
                guard !presented, let mix = ui.exportedMix else { return }
                Task {
                    try? await Task.sleep(for: .milliseconds(500))
                    guard ui.exportedMix?.file == mix.file else { return }
                    ui.exportedMix = nil
                    show.discardExport(mix.file, savedAs: nil)
                }
            }
            // "Open in…" / Share from Files, Mail, AirDrop (iPad) or Finder's Open With (Mac).
            .onOpenURL { url in
                guard url.isFileURL else { return }
                Task { await show.importFiles([url]) }
            }
            .alert("Rename cue", isPresented: Binding(
                get: { ui.renamingCue != nil },
                set: { if !$0 { ui.renamingCue = nil } }
            )) {
                TextField("Cue name", text: $ui.renameText)
                Button("Cancel", role: .cancel) {}
                Button("Save") {
                    if let cue = ui.renamingCue { show.renameCue(id: cue.id, to: ui.renameText) }
                }
            }
            .onAppear { show.refreshOutputName() }
            #if DEBUG
            .task { await DebugLaunchHooks.run(show, ui: ui) }
            #endif
    }

    @ViewBuilder
    private var layout: some View {
        #if os(macOS)
        VStack(spacing: 0) {
            TitleBar(isPad: false)
            HStack(spacing: 0) {
                SetlistSidebar()
                    .frame(width: 214)
                Rectangle().fill(Neon.borderSoft).frame(width: 1)
                DeckView(isPad: false)
            }
        }
        .ignoresSafeArea(.container, edges: .top)
        .frame(minWidth: 820, minHeight: 700)
        .dropDestination(for: URL.self) { urls, _ in
            let audio = urls.filter { UTType(filenameExtension: $0.pathExtension)?.conforms(to: .audio) ?? false }
            guard !audio.isEmpty else { return false }
            Task { await show.importFiles(audio) }
            return true
        }
        #else
        VStack(spacing: 0) {
            TitleBar(isPad: true)
            DeckView(isPad: true)
        }
        // Performance mode: no clock/battery over the title bar; nothing to tap by accident.
        .statusBarHidden(true)
        .persistentSystemOverlays(.hidden)
        #endif
    }
}

// MARK: - Title bar

struct TitleBar: View {
    let isPad: Bool
    @Environment(ShowController.self) private var show

    var body: some View {
        HStack(spacing: 14) {
            #if os(macOS)
            Color.clear.frame(width: 64) // room for the window's traffic lights
            #endif
            Logo()
            if isPad {
                SongPicker()
            } else {
                Text("LIVE PLAYBACK / \(show.library.setlistName.uppercased())")
                    .font(.system(size: 11))
                    .foregroundStyle(Color(hex: 0x999BAB))
                    .padding(.leading, 14)
                    .overlay(alignment: .leading) { Rectangle().fill(Color(hex: 0x343440)).frame(width: 1) }
            }
            Spacer()
        }
        .padding(.horizontal, isPad ? 24 : 17)
        .frame(height: isPad ? 57 : 44)
        .background(isPad ? Neon.sidebar : Neon.titlebar)
        .overlay(alignment: .bottom) { Rectangle().fill(Neon.borderSoft).frame(height: 1) }
    }
}

struct Logo: View {
    var body: some View {
        HStack(spacing: 2) {
            Text("TOTOLAND")
            Text("//").foregroundStyle(Neon.accent)
            Text("MIXZA")
        }
        .font(.system(size: 14, weight: .heavy))
        .tracking(2)
        .foregroundStyle(Color(hex: 0xF1F1FA))
        .fixedSize()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Totoland Mixza")
    }
}

/// Compact song menu used on iPad (and narrow windows).
struct SongPicker: View {
    @Environment(ShowController.self) private var show

    var body: some View {
        Menu {
            ForEach(Array(show.library.songs.enumerated()), id: \.element.id) { index, song in
                Button {
                    show.select(songID: song.id)
                } label: {
                    if song.id == show.currentSongID {
                        Label("\(index + 1).  \(song.title)", systemImage: "play.fill")
                    } else if song.id == show.armedSongID {
                        Label("\(index + 1).  \(song.title)", systemImage: "forward.fill")
                    } else {
                        Text("\(index + 1).  \(song.title)")
                    }
                }
            }
        } label: {
            HStack(spacing: 8) {
                Text(currentLabel).lineLimit(1)
                Image(systemName: "chevron.down").font(.system(size: 9, weight: .bold))
            }
            .font(.mono(12))
            .foregroundStyle(Color(hex: 0xE0DEED))
            .padding(.horizontal, 11)
            .frame(minHeight: 36)
            .background(Neon.chip, in: RoundedRectangle(cornerRadius: 5))
            .overlay(RoundedRectangle(cornerRadius: 5).stroke(Color(hex: 0x434053)))
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .fixedSize()
        .disabled(show.library.songs.isEmpty)
        .accessibilityLabel("Setlist song")
    }

    private var currentLabel: String {
        guard let index = show.library.songs.firstIndex(where: { $0.id == show.currentSongID }) else { return "NO SONGS" }
        return String(format: "%02d / %@", index + 1, show.library.songs[index].title.uppercased())
    }
}

/// A rendered mix (temp .m4a from `ShowController.renderMixForExport()`) handed to the save panel.
struct ExportedMix: FileDocument {
    static let readableContentTypes: [UTType] = [.mpeg4Audio]
    let file: URL

    init(file: URL) { self.file = file }

    init(configuration: ReadConfiguration) throws {
        throw CocoaError(.featureUnsupported)
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        try FileWrapper(url: file, options: .immediate)
    }
}
