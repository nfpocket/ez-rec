import AppKit
import AVFoundation
import SwiftUI

struct EditorView: View {
    @ObservedObject var model: EditorModel
    @State private var showExport = false

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                VStack(spacing: 0) {
                    PreviewArea(model: model)
                    TransportBar(model: model, clock: model.clock, showExport: $showExport)
                }
                Divider()
                InspectorView(model: model)
                    .frame(width: 310)
            }
            Divider()
            TimelinePanel(model: model)
        }
        .frame(minWidth: 1000, minHeight: 680)
        .sheet(isPresented: $showExport) {
            ExportSheet(model: model)
        }
    }
}

// MARK: - Preview

private struct PreviewArea: View {
    @ObservedObject var model: EditorModel

    var body: some View {
        ZStack {
            Color(white: 0.09)
            PlayerLayerView(player: model.player)
                .aspectRatio(CGSize(width: model.project.videoWidth, height: model.project.videoHeight), contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .shadow(color: .black.opacity(0.4), radius: 10, y: 4)
                .padding(18)
                .onTapGesture { model.togglePlay() }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct PlayerLayerView: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> PlayerNSView { PlayerNSView(player: player) }
    func updateNSView(_ view: PlayerNSView, context: Context) {}

    final class PlayerNSView: NSView {
        private let playerLayer = AVPlayerLayer()

        init(player: AVPlayer) {
            super.init(frame: .zero)
            wantsLayer = true
            layer = CALayer()
            layer?.backgroundColor = NSColor.black.cgColor
            playerLayer.player = player
            playerLayer.videoGravity = .resizeAspect
            layer?.addSublayer(playerLayer)
        }

        required init?(coder: NSCoder) { fatalError() }

        override func layout() {
            super.layout()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            playerLayer.frame = bounds
            CATransaction.commit()
        }
    }
}

// MARK: - Transport bar

private struct TransportBar: View {
    @ObservedObject var model: EditorModel
    @ObservedObject var clock: PlaybackClock
    @Binding var showExport: Bool

    var body: some View {
        HStack(spacing: 10) {
            Button(action: model.togglePlay) {
                Image(systemName: model.isPlaying ? "pause.fill" : "play.fill")
                    .frame(width: 18)
            }
            .help("Play / Pause (Space)")

            Text("\(formatTime(model.map.outputTime(source: clock.sourceTime), precise: true)) / \(formatTime(model.map.outputDuration, precise: true))")
                .font(.system(.callout, design: .monospaced))
                .foregroundStyle(.secondary)

            if !model.project.cuts.isEmpty {
                Text("(\(formatTime(model.project.duration - model.map.outputDuration)) cut)")
                    .font(.caption).foregroundStyle(.tertiary)
            }

            Spacer()

            Button { model.cutSelection() } label: { Label("Cut", systemImage: "scissors") }
                .disabled(!model.canCut)
                .help("Remove the selected range (⌫)")
            Button { model.addZoom() } label: { Label("Zoom", systemImage: "plus.magnifyingglass") }
                .help("Zoom into the selected range (Z)")
            Button { model.addCaption() } label: { Label("Caption", systemImage: "captions.bubble") }
                .help("Add a caption for the selected range (C)")

            Divider().frame(height: 18)

            Button {
                showExport = true
            } label: {
                Label("Export", systemImage: "square.and.arrow.up")
                    .padding(.horizontal, 4)
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut("e", modifiers: [.command])
        }
        .controlSize(.regular)
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(Color(nsColor: .windowBackgroundColor))
    }
}

// MARK: - Export

struct ExportSheet: View {
    @ObservedObject var model: EditorModel
    @Environment(\.dismiss) private var dismiss
    @AppStorage("exportResolution") private var resolution: ExportResolution = .p1080
    @AppStorage("exportSRT") private var saveSRT = true

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Export video").font(.title3.weight(.semibold))

            Form {
                Picker("Resolution", selection: $resolution) {
                    ForEach(ExportResolution.allCases) { r in
                        let s = r.size(for: model.project.videoSize)
                        Text("\(r.label)  (\(Int(s.width))×\(Int(s.height)))").tag(r)
                    }
                }
                Toggle("Burn captions into the video", isOn: $model.project.captionStyle.enabled)
                    .disabled(model.project.captions.isEmpty)
                Toggle("Also save captions as .srt file", isOn: $saveSRT)
                    .disabled(model.project.captions.isEmpty)
            }
            .formStyle(.columns)
            .disabled(model.exportProgress != nil)

            Text("Length after edits: \(formatTime(model.map.outputDuration))  ·  MP4")
                .font(.callout).foregroundStyle(.secondary)

            if let p = model.exportProgress {
                ProgressView(value: p) {
                    Text("Exporting… \(Int(p * 100))%").font(.callout)
                }
            }
            if let error = model.exportError {
                Text(error).foregroundStyle(.red).font(.callout)
            }
            if let url = model.lastExportURL, model.exportProgress == nil {
                HStack {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                    Text(url.lastPathComponent).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                }
            }

            HStack {
                Spacer()
                Button(model.lastExportURL == nil ? "Cancel" : "Done") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(model.exportProgress != nil)
                Button("Export…", action: chooseDestination)
                    .keyboardShortcut(.defaultAction)
                    .disabled(model.exportProgress != nil)
            }
        }
        .padding(22)
        .frame(width: 440)
    }

    private func chooseDestination() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.mpeg4Movie]
        panel.nameFieldStringValue = model.project.title + ".mp4"
        panel.directoryURL = FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        model.export(resolution: resolution, saveSRT: saveSRT, to: url)
    }
}
