import AppKit
import SwiftUI

struct InspectorView: View {
    @ObservedObject var model: EditorModel

    var body: some View {
        VStack(spacing: 0) {
            Picker("", selection: $model.tab) {
                ForEach(InspectorTab.allCases) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(12)

            Divider()

            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        switch model.tab {
                        case .cursor: CursorInspector(model: model)
                        case .zoom: ZoomInspector(model: model)
                        case .captions: CaptionInspector(model: model, proxy: proxy)
                        case .cleanup: CleanupInspector(model: model)
                        }
                    }
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }
}

private struct SectionTitle: View {
    let text: String
    var body: some View {
        Text(text.uppercased())
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
    }
}

private struct Hint: View {
    let text: String
    var body: some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

private struct LabeledSlider: View {
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    let format: (Double) -> String

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(title)
                Spacer()
                Text(format(value)).foregroundStyle(.secondary).monospacedDigit()
            }
            .font(.callout)
            Slider(value: $value, in: range)
                .controlSize(.small)
        }
    }
}

// MARK: - Cursor

private struct CursorInspector: View {
    @ObservedObject var model: EditorModel

    var body: some View {
        let style = $model.project.cursor
        VStack(alignment: .leading, spacing: 16) {
            Toggle("Show enhanced cursor", isOn: style.visible)
                .toggleStyle(.switch)

            Group {
                VStack(alignment: .leading, spacing: 6) {
                    SectionTitle(text: "Shape")
                    Picker("", selection: style.shape) {
                        ForEach(CursorShape.allCases) { Text($0.label).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                }

                VStack(alignment: .leading, spacing: 6) {
                    SectionTitle(text: "Color")
                    HStack(spacing: 7) {
                        ForEach(RGBA.presets, id: \.self) { color in
                            let selected = model.project.cursor.color == color
                            Circle()
                                .fill(Color(nsColor: color.nsColor))
                                .overlay(Circle().strokeBorder(Color.primary.opacity(0.25)))
                                .overlay(Circle().inset(by: -3).strokeBorder(Color.accentColor, lineWidth: selected ? 2 : 0))
                                .frame(width: 20, height: 20)
                                .onTapGesture { model.project.cursor.color = color }
                        }
                        ColorPicker("", selection: Binding(
                            get: { Color(nsColor: model.project.cursor.color.nsColor) },
                            set: { model.project.cursor.color = RGBA(NSColor($0)) }
                        ), supportsOpacity: false)
                        .labelsHidden()
                    }
                }

                LabeledSlider(title: "Size", value: style.size, range: 1...3.2) { String(format: "%.1f×", $0) }
                LabeledSlider(title: "Smoothness", value: style.smoothing, range: 0...1) { v in
                    v < 0.25 ? "Precise" : v < 0.7 ? "Smooth" : "Floaty"
                }

                Toggle("Highlight halo", isOn: style.highlight)
                Toggle("Click ripples", isOn: style.clickEffect)
            }
            .disabled(!model.project.cursor.visible)

            if model.cursorRecording == nil || model.cursorRecording?.samples.isEmpty == true {
                Hint(text: "No mouse movement was recorded for this video.")
            } else {
                Hint(text: "Your real cursor was hidden while recording. EZRec redraws it along the path you moved, smoothed out — the tip stays exactly where you clicked.")
            }
        }
    }
}

// MARK: - Zoom

private struct ZoomInspector: View {
    @ObservedObject var model: EditorModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Button {
                model.addZoom()
            } label: {
                Label("Add zoom", systemImage: "plus.magnifyingglass").frame(maxWidth: .infinity)
            }
            Hint(text: "Select a range on the waveform first (or place the playhead), then press Z. Zooms ease in and out smoothly.")

            if !model.project.zooms.isEmpty {
                SectionTitle(text: "Zooms")
                VStack(spacing: 4) {
                    ForEach(model.project.zooms.sorted { $0.start < $1.start }) { z in
                        let selected = model.selection == .zoom(z.id)
                        HStack {
                            Image(systemName: "plus.magnifyingglass")
                            Text("\(formatTime(z.start, precise: true)) – \(formatTime(z.end, precise: true))")
                                .monospacedDigit()
                            Spacer()
                            Text(String(format: "%.1f×", z.scale)).foregroundStyle(.secondary)
                        }
                        .font(.callout)
                        .padding(.horizontal, 8).padding(.vertical, 5)
                        .background(RoundedRectangle(cornerRadius: 6).fill(selected ? Color.blue.opacity(0.35) : Color.primary.opacity(0.05)))
                        .contentShape(Rectangle())
                        .onTapGesture {
                            model.select(.zoom(z.id))
                            model.seek(source: z.start)
                        }
                    }
                }
            }

            if case .zoom(let id) = model.selection, let zoom = model.zoomBinding(id) {
                Divider()
                SelectedZoomEditor(model: model, zoom: zoom)
            }
        }
    }
}

private struct SelectedZoomEditor: View {
    @ObservedObject var model: EditorModel
    @Binding var zoom: ZoomSegment

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionTitle(text: "Selected zoom")
            LabeledSlider(title: "Zoom level", value: $zoom.scale, range: 1.2...4) { String(format: "%.1f×", $0) }

            Picker("Focus", selection: $zoom.followCursor) {
                Text("Follow cursor").tag(true)
                Text("Fixed spot").tag(false)
            }
            .pickerStyle(.segmented)

            if zoom.followCursor {
                LabeledSlider(title: "Follow speed", value: $zoom.followSpeed, range: 0...1) { v in
                    v < 0.2 ? "Calm" : v < 0.55 ? "Balanced" : v < 0.85 ? "Quick" : "Snappy"
                }
                Hint(text: "Higher values keep the pointer centred; lower values pan more gently.")
            } else {
                Hint(text: "Click or drag in the frame to choose what to zoom into.")
                FocusPicker(image: model.focusFrame, aspect: model.project.videoSize, zoom: $zoom)
            }

            Button(role: .destructive) {
                model.deleteSelection()
            } label: {
                Label("Delete zoom", systemImage: "trash")
            }
        }
        .onAppear { model.ensureFocusFrame(for: zoom.id) }
    }
}

private struct FocusPicker: View {
    let image: CGImage?
    let aspect: CGSize
    @Binding var zoom: ZoomSegment

    var body: some View {
        GeometryReader { geo in
            let size = geo.size
            let w = size.width / zoom.scale, h = size.height / zoom.scale
            let cx = min(max(zoom.focusX * size.width, w / 2), size.width - w / 2)
            let cy = min(max(zoom.focusY * size.height, h / 2), size.height - h / 2)
            ZStack(alignment: .topLeading) {
                if let image {
                    Image(decorative: image, scale: 1).resizable()
                } else {
                    Color.black
                }
                Color.black.opacity(0.45)
                    .mask(
                        Rectangle()
                            .overlay(Rectangle().frame(width: w, height: h).position(x: cx, y: cy).blendMode(.destinationOut))
                            .compositingGroup()
                    )
                Rectangle()
                    .strokeBorder(Color.accentColor, lineWidth: 2)
                    .frame(width: w, height: h)
                    .position(x: cx, y: cy)
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { v in
                zoom.focusX = min(max(v.location.x / size.width, 0), 1)
                zoom.focusY = min(max(v.location.y / size.height, 0), 1)
            })
        }
        .aspectRatio(aspect, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: 6))
    }
}

// MARK: - Captions

private struct CaptionInspector: View {
    @ObservedObject var model: EditorModel
    let proxy: ScrollViewProxy
    @State private var confirmReplace = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Language").font(.callout)
                Spacer()
                Picker("", selection: $model.project.captionLanguage) {
                    if !model.languages.contains(where: { $0.id == model.project.captionLanguage }) {
                        Text(Locale.current.localizedString(forIdentifier: model.project.captionLanguage) ?? model.project.captionLanguage)
                            .tag(model.project.captionLanguage)
                    }
                    ForEach(model.languages) { Text($0.name).tag($0.id) }
                }
                .labelsHidden()
                .frame(maxWidth: 180)
            }

            if let status = model.transcriptionStatus {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(status).font(.callout)
                }
            } else {
                Button {
                    if model.project.captions.isEmpty { model.generateCaptions() } else { confirmReplace = true }
                } label: {
                    Label(model.project.captions.isEmpty ? "Generate captions" : "Regenerate captions",
                          systemImage: "waveform.badge.magnifyingglass")
                        .frame(maxWidth: .infinity)
                }
                .controlSize(.large)
                .buttonStyle(.borderedProminent)
                .confirmationDialog("Replace the existing captions?", isPresented: $confirmReplace) {
                    Button("Replace Captions", role: .destructive) { model.generateCaptions() }
                } message: {
                    Text("Your caption edits will be replaced. You can undo this with ⌘Z.")
                }
            }
            if let error = model.transcriptionError {
                Text(error).font(.caption).foregroundStyle(.red)
            }
            Hint(text: "Speech is transcribed on this Mac — nothing is uploaded.")

            Divider()

            Toggle("Show captions in video", isOn: $model.project.captionStyle.enabled)
            Picker("Position", selection: $model.project.captionStyle.position) {
                Text("Bottom").tag(CaptionPosition.bottom)
                Text("Top").tag(CaptionPosition.top)
            }
            .pickerStyle(.segmented)
            LabeledSlider(title: "Text size", value: $model.project.captionStyle.fontScale, range: 0.6...1.8) {
                String(format: "%.0f%%", $0 * 100)
            }

            Divider()

            HStack {
                SectionTitle(text: "\(model.project.captions.count) captions")
                Spacer()
                Button {
                    model.addCaption()
                } label: {
                    Label("Add", systemImage: "plus")
                }
                .controlSize(.small)
            }

            LazyVStack(spacing: 6) {
                ForEach(model.project.captions) { caption in
                    CaptionRow(model: model, caption: model.captionBinding(caption))
                        .id(caption.id)
                }
            }
        }
        .onChange(of: model.selection) { _, selection in
            if case .caption(let id) = selection {
                withAnimation { proxy.scrollTo(id, anchor: .center) }
            }
        }
    }
}

private struct CaptionRow: View {
    @ObservedObject var model: EditorModel
    @Binding var caption: Caption

    var body: some View {
        let selected = model.selection == .caption(caption.id)
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Button {
                    model.select(.caption(caption.id))
                    model.seek(source: caption.start)
                } label: {
                    Text("\(formatTime(caption.start, precise: true)) – \(formatTime(caption.end, precise: true))")
                        .font(.caption.monospacedDigit())
                }
                .buttonStyle(.link)
                Spacer()
                Button {
                    model.cutCaption(caption.id)
                } label: {
                    Image(systemName: "scissors")
                }
                .buttonStyle(.borderless)
                .help("Cut this part of the video (e.g. a stumble)")
                Button {
                    model.select(.caption(caption.id))
                    model.deleteSelection()
                } label: {
                    Image(systemName: "xmark")
                }
                .buttonStyle(.borderless)
                .help("Delete caption")
            }
            TextField("Caption text", text: $caption.text, axis: .vertical)
                .textFieldStyle(.plain)
                .font(.callout)
                .lineLimit(1...4)
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 7).fill(selected ? Color.purple.opacity(0.22) : Color.primary.opacity(0.05)))
        .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(selected ? Color.purple.opacity(0.8) : .clear))
    }
}

// MARK: - Pauses & cuts

private struct CleanupInspector: View {
    @ObservedObject var model: EditorModel

    var body: some View {
        let pauses = model.pendingSilences
        let saved = pauses.reduce(0) { $0 + $1.duration }
        VStack(alignment: .leading, spacing: 14) {
            SectionTitle(text: "Pauses")
            if model.analyzing {
                HStack(spacing: 8) { ProgressView().controlSize(.small); Text("Listening for pauses…").font(.callout) }
            } else if model.analysis == nil {
                Hint(text: "This recording has no audio, so pauses can't be detected.")
            } else {
                Text(pauses.isEmpty
                     ? "No pauses left to remove."
                     : "Found \(pauses.count) pause\(pauses.count == 1 ? "" : "s") (yellow in the timeline). Removing them saves \(String(format: "%.1f", saved)) s.")
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                Button {
                    model.removePauses()
                } label: {
                    Label("Remove all pauses", systemImage: "scissors").frame(maxWidth: .infinity)
                }
                .controlSize(.large)
                .buttonStyle(.borderedProminent)
                .disabled(pauses.isEmpty)

                VStack(alignment: .leading, spacing: 10) {
                    LabeledSlider(title: "Silence level", value: Binding(
                        get: { model.effectiveThreshold },
                        set: { model.project.silence.thresholdDB = $0 }
                    ), range: -70 ... -20) { v in
                        String(format: "%.0f dB", v) + (model.project.silence.thresholdDB == nil ? " (auto)" : "")
                    }
                    if model.project.silence.thresholdDB != nil {
                        Button("Reset to automatic") { model.project.silence.thresholdDB = nil }
                            .buttonStyle(.link).font(.caption)
                    }
                    LabeledSlider(title: "Shortest pause", value: $model.project.silence.minDuration, range: 0.3...2.5) {
                        String(format: "%.1f s", $0)
                    }
                    LabeledSlider(title: "Breathing room", value: $model.project.silence.padding, range: 0.05...0.5) {
                        String(format: "%.2f s", $0)
                    }
                }
            }

            Divider()

            SectionTitle(text: "Stumbles")
            Hint(text: "Drag across the waveform to select a stumble, then press ⌫ (or the Cut button). Tip: generate captions first — the text shows you exactly where the stumbles are, and each caption has a ✂︎ button.")

            Divider()

            HStack {
                SectionTitle(text: "\(model.project.cuts.count) cuts")
                Spacer()
                if !model.project.cuts.isEmpty {
                    Button("Restore all") { model.restoreAllCuts() }
                        .controlSize(.small)
                }
            }
            ForEach(model.project.cuts, id: \.self) { cut in
                let selected = model.selection == .cut(cut)
                HStack {
                    Image(systemName: "scissors").foregroundStyle(.red)
                    Text("\(formatTime(cut.start, precise: true)) – \(formatTime(cut.end, precise: true))")
                        .font(.callout.monospacedDigit())
                    Text(String(format: "%.1fs", cut.duration)).font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("Restore") { model.restoreCut(cut) }
                        .controlSize(.small)
                }
                .padding(.horizontal, 8).padding(.vertical, 4)
                .background(RoundedRectangle(cornerRadius: 6).fill(selected ? Color.red.opacity(0.18) : Color.primary.opacity(0.05)))
                .contentShape(Rectangle())
                .onTapGesture { model.select(.cut(cut)) }
            }
        }
    }
}
