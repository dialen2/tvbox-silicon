import SwiftUI
import TVCore

/// Settings › Local Cache › Models: every AI model the app can use, none of them in the install. Each is
/// downloaded here or on first use, from the author's CDN or the maker's direct link (the other is tried
/// when the first fails), and deleted here when the space matters more. Waifu2x, Anime4K and AI Coloring
/// have always worked this way; this page is where that is visible and manageable, and where the audio
/// model (about 112 MB) is fetched before it is ever used.
struct ModelManagementView: View {
    @State private var models = AIUpscaleModels.shared
    @State private var audio = AudioEnhancement.shared

    var body: some View {
        SettingsPage(title: L10n.text("Models"), symbol: "cpu", glassCards: true) {
            SettingsGroup(title: L10n.text("Download Source"),
                          footer: L10n.text("Models are fetched from the chosen source first; if that fails, the other is tried. The author's CDN works where GitHub is blocked. The direct link is the maker's own, for fetching through your own proxy. Either way the download is checked before it is kept.")) {
                Picker(selection: Binding(get: { models.source }, set: { models.source = $0 })) {
                    ForEach(AIUpscaleModels.Source.allCases, id: \.self) { source in
                        Text(source.title).tag(source)
                    }
                } label: {
                    FormLabel(symbol: "arrow.down.circle", tint: .blue, title: L10n.text("Download Source"))
                }
                .accessibilityIdentifier("models.source")
            }
            SettingsGroup(title: L10n.text("Picture Models"),
                          footer: L10n.text("Waifu2x, Anime4K and AI Coloring do not ship in the app. Each downloads the first time it is chosen, or from here, and downloads again after deletion when it is used.")) {
                ForEach(AIUpscaleModels.known) { known in
                    row(id: known.id, title: known.title, note: known.note) {
                        Task { try? await models.prepare(known.id, retry: true) }
                    } remove: {
                        models.remove(known.id)
                    }
                }
            }
            SettingsGroup(title: L10n.text("Audio Enhancement"),
                          footer: L10n.text("Estimates the detail low-bitrate MP3s lost (audioreconstruction, MIT). It works offline: a downloaded or kept MP3 under 192 kbps is enhanced in the background while it plays as it is, and the enhanced copy plays next time. Higher-bitrate songs are left alone: measured against the lossless track, the model does not improve them. Streams are not enhanced.")) {
                Toggle(isOn: Binding(get: { audio.enabled }, set: { audio.enabled = $0 })) {
                    FormLabel(symbol: "waveform", tint: .pink, title: L10n.text("Enhance Low-Bitrate MP3s"))
                }
                .accessibilityIdentifier("models.audioEnhancement")
                row(id: AudioEnhancement.modelID,
                    title: L10n.text("Audio Model"),
                    note: L10n.text("About 112 MB, downloaded only when you ask."),
                    state: audio.state) {
                    Task { await audio.download() }
                } remove: {
                    audio.remove()
                }
            }
        }
        .task { audio.refresh() }
    }

    /// One model: what it is, where it stands, and Download or Delete. While it downloads, how far it has
    /// got; after a failure, why, with the button to try the other source by trying again.
    private func row(id: String, title: String, note: String,
                     state: AIUpscaleModels.State? = nil,
                     download: @escaping () -> Void, remove: @escaping () -> Void) -> some View {
        let state = state ?? models.state(id)
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                    Text(note).font(.footnote).foregroundStyle(.secondary)
                    switch state {
                    case .ready:
                        Text(L10n.text("Downloaded")).font(.footnote).foregroundStyle(.secondary)
                    case .downloading(let done):
                        ProgressView(value: done).frame(maxWidth: 180)
                    case .failed(let message):
                        Text(message).font(.footnote).foregroundStyle(.red)
                    case .missing:
                        Text(L10n.text("Not downloaded")).font(.footnote).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                switch state {
                case .ready:
                    Button(L10n.text("Delete"), role: .destructive, action: remove)
                        .accessibilityIdentifier("models.delete.\(id)")
                case .downloading:
                    ProgressView()
                case .missing, .failed:
                    Button(L10n.text("Download"), action: download)
                        .accessibilityIdentifier("models.download.\(id)")
                }
            }
        }
    }
}
