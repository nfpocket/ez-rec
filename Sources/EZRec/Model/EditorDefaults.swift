import Foundation

/// The look you last chose in the editor (cursor, captions, pause detection,
/// zoom). New recordings start with these instead of the factory defaults.
struct EditorDefaults: Codable, Equatable {
    var cursor = CursorStyle()
    var captionStyle = CaptionStyle()
    var captionLanguage: String?
    var silenceMinDuration = SilenceSettings().minDuration
    var silencePadding = SilenceSettings().padding
    var zoomScale = 2.0
    var zoomFollowSpeed = ZoomSegment.defaultFollowSpeed
    var keys = KeystrokeStyle()

    private static let key = "editorDefaults"

    static var current: EditorDefaults {
        get {
            guard let data = UserDefaults.standard.data(forKey: key),
                  let value = try? JSONDecoder().decode(EditorDefaults.self, from: data) else { return EditorDefaults() }
            return value
        }
        set {
            if let data = try? JSONEncoder().encode(newValue) { UserDefaults.standard.set(data, forKey: key) }
        }
    }

    /// Applies the remembered look to a freshly recorded project.
    func apply(to project: inout Project) {
        project.cursor = cursor
        project.captionStyle = captionStyle
        if let captionLanguage { project.captionLanguage = captionLanguage }
        project.silence.minDuration = silenceMinDuration
        project.silence.padding = silencePadding
        project.keys = keys
    }

    /// Remembers whatever the user just changed in `project` (compared with `old`).
    static func remember(changesFrom old: Project, to project: Project) {
        var d = current
        if old.cursor != project.cursor { d.cursor = project.cursor }
        if old.captionStyle != project.captionStyle { d.captionStyle = project.captionStyle }
        if old.captionLanguage != project.captionLanguage { d.captionLanguage = project.captionLanguage }
        if old.silence.minDuration != project.silence.minDuration { d.silenceMinDuration = project.silence.minDuration }
        if old.silence.padding != project.silence.padding { d.silencePadding = project.silence.padding }
        if old.keys != project.keys { d.keys = project.keys }
        for z in project.zooms {
            guard let before = old.zooms.first(where: { $0.id == z.id }) else { continue }
            if before.scale != z.scale { d.zoomScale = z.scale }
            if before.followSpeed != z.followSpeed { d.zoomFollowSpeed = z.followSpeed }
        }
        if d != current { current = d }
    }
}

extension EditorDefaults {
    init(from decoder: Decoder) throws {
        self.init()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        cursor = c.value(.cursor, or: cursor)
        captionStyle = c.value(.captionStyle, or: captionStyle)
        captionLanguage = try? c.decodeIfPresent(String.self, forKey: .captionLanguage)
        silenceMinDuration = c.value(.silenceMinDuration, or: silenceMinDuration)
        silencePadding = c.value(.silencePadding, or: silencePadding)
        zoomScale = c.value(.zoomScale, or: zoomScale)
        zoomFollowSpeed = c.value(.zoomFollowSpeed, or: zoomFollowSpeed)
        keys = c.value(.keys, or: keys)
    }
}
