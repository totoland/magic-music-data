import NeonCueKit
import SwiftUI

/// Mac sidebar: tonight's setlist. Click = load (or arm while playing). Reorder/delete in edit mode.
struct SetlistSidebar: View {
    @Environment(ShowController.self) private var show
    @Environment(UIState.self) private var ui

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Kicker(text: "Tonight’s setlist")
            Text(show.library.setlistName)
                .font(.system(size: 19, weight: .semibold))
                .tracking(-0.6)
                .padding(.vertical, 5)
            Text("\(String(format: "%02d", show.library.songs.count)) SONGS · \(TimeFormat.minutesSeconds(show.library.totalDuration))")
                .font(.mono(11))
                .foregroundStyle(Color(hex: 0x9292A6))
                .padding(.bottom, 20)

            List {
                ForEach(Array(show.library.songs.enumerated()), id: \.element.id) { index, song in
                    SongRow(index: index, song: song)
                        .listRowInsets(EdgeInsets(top: 3, leading: 0, bottom: 3, trailing: 0))
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                        .contextMenu {
                            Button("Edit Details…") { ui.editingSongID = song.id }
                            Divider()
                            Button("Remove from Library", role: .destructive) { show.deleteSong(id: song.id) }
                        }
                        .moveDisabled(show.isLocked)
                }
                .onMove { show.moveSongs(from: $0, to: $1) }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .environment(\.defaultMinListRowHeight, 1)

            HStack(spacing: 6) {
                Button {
                    ui.isImporterPresented = true
                } label: {
                    Label("IMPORT AUDIO", systemImage: "plus")
                        .font(.system(size: 11, weight: .semibold))
                        .tracking(1)
                        .frame(maxWidth: .infinity, minHeight: 34)
                        .overlay(RoundedRectangle(cornerRadius: 5).stroke(Neon.padBorder, style: StrokeStyle(lineWidth: 1, dash: [4, 3])))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                Button { ui.isLinkSheetPresented = true } label: {
                    Image(systemName: "link")
                        .font(.system(size: 11, weight: .semibold))
                        .frame(width: 34, height: 34)
                        .overlay(RoundedRectangle(cornerRadius: 5).stroke(Neon.padBorder, style: StrokeStyle(lineWidth: 1, dash: [4, 3])))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Import from Link… (⇧⌘O): YouTube, Dropbox, Google Drive or a direct audio link")
            }
            .foregroundStyle(Neon.muted)
            .padding(.top, 10)
            .help("Import audio files (⌘O) — or drop them on the window")

            HStack(spacing: 6) {
                Text("●").foregroundStyle(Color(hex: 0x69DFB3))
                Text("All files available offline")
            }
            .font(.system(size: 11))
            .foregroundStyle(Color(hex: 0x8C8CA2))
            .padding(.top, 16)
            .padding(.horizontal, 6)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 22)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(Neon.sidebar)
    }
}

struct SongRow: View {
    let index: Int
    let song: Song
    @Environment(ShowController.self) private var show
    @State private var hovering = false

    private var isCurrent: Bool { song.id == show.currentSongID }
    private var isArmed: Bool { song.id == show.armedSongID }

    var body: some View {
        Button {
            show.select(songID: song.id)
        } label: {
            HStack(alignment: .top, spacing: 6) {
                Text(String(format: "%02d", index + 1))
                    .font(.mono(11))
                    .foregroundStyle(isCurrent ? Neon.accent : Neon.dim)
                    .frame(width: 20, alignment: .leading)
                    .padding(.top, 1)
                VStack(alignment: .leading, spacing: 5) {
                    Text(song.title.uppercased())
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(isCurrent ? Neon.accent : Neon.text)
                        .lineLimit(2)
                    Text(detail)
                        .font(.mono(11))
                        .foregroundStyle(Color(hex: 0xAAAABD))
                }
                Spacer(minLength: 0)
                if isArmed {
                    Text("NEXT")
                        .font(.mono(9, .bold))
                        .padding(.horizontal, 5).padding(.vertical, 2)
                        .foregroundStyle(Neon.magenta)
                        .overlay(RoundedRectangle(cornerRadius: 3).stroke(Neon.magentaBorder))
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 13)
            .frame(maxWidth: .infinity, minHeight: 64, alignment: .leading)
            .background(background, in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(border))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityAddTraits(isCurrent ? .isSelected : [])
    }

    private var detail: String {
        let bpm = song.bpm.map { "\(Int($0)) BPM / " } ?? ""
        return bpm + TimeFormat.minutesSeconds(song.duration)
    }

    private var background: Color {
        if isCurrent { return Neon.accentSurface }
        if isArmed { return Neon.magentaSurface }
        return hovering ? Color(hex: 0x1A1A29) : .clear
    }

    private var border: Color {
        if isCurrent { return Neon.accentBorder }
        if isArmed { return Neon.magentaBorder }
        return .clear
    }
}

/// iPad setlist manager (reorder / delete / edit) — opened from the deck in edit mode.
struct SetlistSheet: View {
    @Environment(ShowController.self) private var show
    @Environment(UIState.self) private var ui
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                ForEach(Array(show.library.songs.enumerated()), id: \.element.id) { index, song in
                    Button {
                        dismiss()
                        ui.editingSongID = song.id
                    } label: {
                        HStack {
                            Text(String(format: "%02d", index + 1)).font(.mono(12)).foregroundStyle(Neon.dim)
                            Text(song.title.uppercased()).font(.system(size: 14, weight: .semibold))
                            Spacer()
                            Text(TimeFormat.minutesSeconds(song.duration)).font(.mono(12)).foregroundStyle(Neon.muted)
                        }
                    }
                    .listRowBackground(Neon.pad)
                }
                .onMove { show.moveSongs(from: $0, to: $1) }
                .onDelete { offsets in
                    for id in offsets.map({ show.library.songs[$0].id }) { show.deleteSong(id: id) }
                }
            }
            .scrollContentBackground(.hidden)
            .background(Neon.background)
            .navigationTitle(show.library.setlistName)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
                #if os(iOS)
                ToolbarItem(placement: .primaryAction) { EditButton() }
                #endif
            }
        }
        .preferredColorScheme(.dark)
    }
}

/// Edit title / artist / BPM / key. BPM is groundwork for quantized jumps later.
struct SongEditor: View {
    let song: Song
    @Environment(ShowController.self) private var show
    @Environment(\.dismiss) private var dismiss
    @State private var title = ""
    @State private var artist = ""
    @State private var bpm = ""
    @State private var key = ""
    @State private var beatsPerBar = 4

    var body: some View {
        NavigationStack {
            Form {
                Section("Song") {
                    TextField("Title", text: $title)
                    TextField("Artist", text: $artist)
                }
                Section {
                    TextField("BPM", text: $bpm)
                        #if os(iOS)
                        .keyboardType(.decimalPad)
                        #endif
                    Stepper("Time signature: \(beatsPerBar)/4", value: $beatsPerBar, in: 2...12)
                    TextField("Key (e.g. F♯m)", text: $key)
                } header: {
                    Text("Musical info")
                } footer: {
                    Text("Use AUTO BPM in edit mode to detect tempo and bar 1 from the audio.")
                }
                Section {
                    LabeledContent("File", value: song.formatDescription)
                    LabeledContent("Duration", value: TimeFormat.minutesSeconds(song.duration))
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Edit Song")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        show.updateSong(id: song.id, title: title, artist: artist,
                                        bpm: Double(bpm.replacingOccurrences(of: ",", with: ".")), key: key,
                                        beatsPerBar: beatsPerBar)
                        dismiss()
                    }
                }
            }
        }
        .frame(minWidth: 380, minHeight: 360)
        .preferredColorScheme(.dark)
        .onAppear {
            title = song.title
            artist = song.artist
            bpm = song.bpm.map { $0.rounded() == $0 ? String(Int($0)) : String($0) } ?? ""
            key = song.key ?? ""
            beatsPerBar = song.beatsPerBar ?? 4
        }
    }
}
