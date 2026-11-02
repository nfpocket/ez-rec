import AppKit

let arguments = CommandLine.arguments

func argument(after flag: String) -> String? {
    guard let i = arguments.firstIndex(of: flag), i + 1 < arguments.count else { return nil }
    return arguments[i + 1]
}

if let path = argument(after: "--make-iconset") {
    do {
        try AppIcon.writeIconset(to: URL(fileURLWithPath: path))
        exit(0)
    } catch {
        FileHandle.standardError.write("iconset failed: \(error)\n".data(using: .utf8)!)
        exit(1)
    }
}

if let path = argument(after: "--selftest") {
    Task {
        let ok = await SelfTest.run(directory: URL(fileURLWithPath: path))
        exit(ok ? 0 : 1)
    }
    RunLoop.main.run()
}

if let project = argument(after: "--snapshot-ui"), let out = argument(after: "--out") {
    Task { @MainActor in
        let ok = await SelfTest.snapshotUI(folder: URL(fileURLWithPath: project), outDir: URL(fileURLWithPath: out))
        exit(ok ? 0 : 1)
    }
    RunLoop.main.run()
}

if let seconds = argument(after: "--record-test").flatMap(Double.init), let path = argument(after: "--out") {
    Task {
        let ok = await SelfTest.recordTest(seconds: seconds, directory: URL(fileURLWithPath: path))
        exit(ok ? 0 : 1)
    }
    RunLoop.main.run()
}

let app = NSApplication.shared
let delegate = MainActor.assumeIsolated { AppDelegate() }
app.delegate = delegate
app.setActivationPolicy(.accessory)   // menu bar app; becomes .regular while windows are open
app.run()
