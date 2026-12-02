import AppKit
import SwiftUI

/// The small launcher window: choose what to record, start, open past recordings.
struct RecorderView: View {
    @ObservedObject var recorder: Recorder
    var openProject: (URL) -> Void
    @State private var openAtLogin = LoginItem.isEnabled

    private var startTitle: String {
        switch recorder.phase {
        case .idle: return "Record…"
        case .selecting: return "Choosing what to record…"
        default: return "Recording…"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 10) {
                    Image(nsImage: NSApp.applicationIconImage)
                        .resizable()
                        .frame(width: 36, height: 36)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("EZRec").font(.title2.weight(.semibold))
                        Text("Record a demo — the cursor gets polished automatically.")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                }

                if !recorder.hasScreenPermission {
                    PermissionBanner(recorder: recorder)
                }

                Form {
                    Toggle("Record microphone", isOn: $recorder.micEnabled)
                    Toggle("3‑second countdown", isOn: $recorder.countdownEnabled)
                    HStack {
                        Toggle("Record keystrokes", isOn: Binding(get: { recorder.keysEnabled },
                                                                  set: { recorder.keysEnabled = $0 }))
                            .help("You choose what to show in the editor.")
                        if recorder.keysNeedPermission {
                            Button("Allow…") { recorder.askForKeyPermission() }
                                .controlSize(.small)
                                .help("Needs the Input Monitoring permission")
                        }
                    }
                    Toggle("Open EZRec at login", isOn: $openAtLogin)
                        .onChange(of: openAtLogin) { _, enabled in
                            if enabled != LoginItem.isEnabled { LoginItem.set(enabled) }
                            openAtLogin = LoginItem.isEnabled
                        }
                }
                .formStyle(.columns)

                Button { recorder.start() } label: {
                    HStack(spacing: 8) {
                        Circle().fill(.red).frame(width: 10, height: 10)
                        Text(startTitle).font(.headline)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
                }
                .controlSize(.large)
                .buttonStyle(.borderedProminent)
                .tint(Color(nsColor: .controlAccentColor))
                .keyboardShortcut("r", modifiers: [.command])
                .disabled(recorder.phase != .idle)

                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "menubar.arrow.up.rectangle")
                        .foregroundStyle(.secondary)
                    Text("Then pick Whole Screen, Window or Area. EZRec lives in your menu bar (\(Image(systemName: "record.circle"))): start from there any time and click it again to stop. You can close this window.")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if let error = recorder.errorMessage {
                    Text(error)
                        .font(.callout)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(20)

            Divider()

            HStack {
                Text("Recent recordings").font(.headline)
                Spacer()
                Button("Open Folder") { NSWorkspace.shared.open(ProjectStore.root) }
                    .buttonStyle(.link)
            }
            .padding(.horizontal, 20)
            .padding(.top, 12)
            .padding(.bottom, 6)

            if recorder.recents.isEmpty {
                Text("Nothing yet. Your recordings are saved in ~/Movies/EZRec.")
                    .font(.callout).foregroundStyle(.secondary)
                    .padding(.horizontal, 20)
                    .padding(.bottom, 20)
                Spacer(minLength: 0)
            } else {
                List(recorder.recents) { entry in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(entry.project.title).lineLimit(1)
                            Text(formatTime(entry.project.duration) + "  ·  \(entry.project.videoWidth)×\(entry.project.videoHeight)")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Edit") { openProject(entry.folder) }
                    }
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2) { openProject(entry.folder) }
                }
                .listStyle(.inset)
            }
        }
        .frame(width: 440)
        .frame(minHeight: 460)
        .task { await recorder.refreshDisplays() }
    }
}

private struct PermissionBanner: View {
    @ObservedObject var recorder: Recorder

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 6) {
                Text("Screen Recording permission needed").font(.callout.weight(.semibold))
                Text("Allow EZRec under System Settings › Privacy & Security › Screen & System Audio Recording. macOS may ask you to reopen the app afterwards.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("Grant Access…") { recorder.requestScreenPermission() }
                    Button("Check Again") { Task { await recorder.refreshDisplays() } }
                }
                .controlSize(.small)
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.orange.opacity(0.12)))
    }
}

struct CountdownView: View {
    @ObservedObject var recorder: Recorder

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 36, style: .continuous)
                .fill(.black.opacity(0.72))
            if case .countdown(let n) = recorder.phase {
                Text("\(n)")
                    .font(.system(size: 120, weight: .bold, design: .rounded))
                    .foregroundStyle(.white)
                    .contentTransition(.numericText(countsDown: true))
                    .animation(.snappy, value: n)
            }
        }
        .frame(width: 220, height: 220)
    }
}

struct RecordingHUDView: View {
    @ObservedObject var recorder: Recorder
    @State private var pulse = false

    var body: some View {
        HStack(spacing: 12) {
            Circle()
                .fill(.red)
                .frame(width: 10, height: 10)
                .opacity(pulse ? 0.35 : 1)
                .animation(.easeInOut(duration: 0.8).repeatForever(), value: pulse)
                .onAppear { pulse = true }

            TimelineView(.periodic(from: .now, by: 0.5)) { context in
                Text(formatTime(context.date.timeIntervalSince(recorder.startDate ?? context.date)))
                    .font(.system(.body, design: .monospaced).weight(.medium))
                    .foregroundStyle(.white)
                    .frame(width: 52, alignment: .leading)
            }

            Button(action: recorder.stop) {
                Label("Stop", systemImage: "stop.fill")
                    .font(.callout.weight(.semibold))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Capsule().fill(.red))
                    .foregroundStyle(.white)
            }
            .buttonStyle(.plain)
            .help("Stop recording and open the editor")

            Button(action: recorder.discard) {
                Image(systemName: "trash")
                    .foregroundStyle(.white.opacity(0.75))
            }
            .buttonStyle(.plain)
            .help("Discard this recording")
        }
        .padding(.horizontal, 16)
        .frame(width: 248, height: 52)
        .background(Capsule().fill(.black.opacity(0.82)))
        .overlay(Capsule().strokeBorder(.white.opacity(0.12)))
    }
}
