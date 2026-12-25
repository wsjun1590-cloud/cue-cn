import CoreGraphics
import Foundation
import Observation

enum FollowMode: String, CaseIterable, Identifiable, Codable {
    case voice, auto, tilt
    var id: String { rawValue }
    var title: String {
        switch self {
        case .voice: return "语音跟读"
        case .auto: return "匀速滚屏"
        case .tilt: return "体感倾斜"
        }
    }
    var shortTitle: String {
        switch self {
        case .voice: return "语音"
        case .auto: return "匀速"
        case .tilt: return "倾斜"
        }
    }
}

enum FontSizePreset: Int, CaseIterable, Identifiable, Codable {
    case small = 0
    case medium = 1
    case large = 2
    case extraLarge = 3

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .small: return "小"
        case .medium: return "中"
        case .large: return "大"
        case .extraLarge: return "特"
        }
    }

    var fullTitle: String {
        switch self {
        case .small: return "小"
        case .medium: return "中"
        case .large: return "大"
        case .extraLarge: return "特大"
        }
    }

    var points: Double {
        switch self {
        case .small: return 20
        case .medium: return 26
        case .large: return 34
        case .extraLarge: return 42
        }
    }

    static func nearest(to points: Double) -> FontSizePreset {
        if points <= 23 { return .small }
        if points <= 30 { return .medium }
        if points <= 38 { return .large }
        return .extraLarge
    }
}

enum ScrollSpeedPreset: Int, CaseIterable, Identifiable, Codable {
    case slow = 0
    case medium = 1
    case fast = 2

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .slow: return "慢"
        case .medium: return "中"
        case .fast: return "快"
        }
    }

    /// Characters per minute for Chinese scripts (~4.0 / 5.5 / 7.0 chars/sec).
    var charsPerMinute: Double {
        switch self {
        case .slow: return 240
        case .medium: return 330
        case .fast: return 420
        }
    }

    var subtitle: String {
        switch self {
        case .slow: return "慢 · 4.0字/秒"
        case .medium: return "中 · 5.5字/秒"
        case .fast: return "快 · 7.0字/秒"
        }
    }

    static func nearest(to cpm: Double) -> ScrollSpeedPreset {
        if cpm <= 285 { return .slow }
        if cpm <= 375 { return .medium }
        return .fast
    }
}

enum SpeechLanguage: String, CaseIterable, Identifiable, Codable {
    case chinese = "zh-CN"
    case english = "en-US"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .chinese: return "中文（支持中英混排）"
        case .english: return "English"
        }
    }
}

enum PointsLayout: String, CaseIterable, Identifiable, Codable {
    case off, pinned, only
    var id: String { rawValue }
    var title: String {
        switch self {
        case .off: return "纯文稿"
        case .pinned: return "文稿+要点"
        case .only: return "仅要点"
        }
    }
}

/// Floating window aspect shapes over the native Camera app (inspired by UmTake).
enum WindowShape: String, CaseIterable, Identifiable, Codable {
    case ticker, upright, landscape
    var id: String { rawValue }
    var title: String {
        switch self {
        case .ticker: return "贴镜头窄条"
        case .upright: return "竖屏标准"
        case .landscape: return "横屏侧栏"
        }
    }
    var shortTitle: String {
        switch self {
        case .ticker: return "窄条"
        case .upright: return "竖屏"
        case .landscape: return "横屏"
        }
    }
    /// Width ÷ height of the text canvas as you read it.
    var aspect: Double {
        switch self {
        case .ticker: return 2.2
        case .upright: return 1.5
        case .landscape: return 2.0 / 3.0
        }
    }
    var canvasWidth: CGFloat {
        switch self {
        case .ticker: return 400
        case .upright: return 400
        case .landscape: return 260
        }
    }
}

/// App-wide preferences persisted in UserDefaults.
@Observable
final class PrompterSettings {
    static let shared = PrompterSettings()

    var fontSize: Double { didSet { save("fontSize", fontSize) } }
    var readingLine: Double { didSet { save("readingLine2", readingLine) } }
    var shape: WindowShape { didSet { save("shape", shape.rawValue) } }
    var mode: FollowMode { didSet { save("mode", mode.rawValue) } }
    var autoSpeed: Double { didSet { save("autoSpeed", autoSpeed) } }
    var language: SpeechLanguage { didSet { save("speechLanguage", language.rawValue) } }
    var onDeviceOnly: Bool { didSet { save("onDeviceOnly", onDeviceOnly) } }
    var tiltSensitivity: Double { didSet { save("tiltSensitivity", tiltSensitivity) } }
    var tiltReversed: Bool { didSet { save("tiltReversed", tiltReversed) } }
    var tiltInVoice: Bool { didSet { save("tiltInVoice", tiltInVoice) } }
    var voiceCommands: Bool { didSet { save("voiceCommands", voiceCommands) } }
    var dimSpoken: Bool { didSet { save("dimSpoken", dimSpoken) } }
    var margin: Double { didSet { save("margin", margin) } }
    var lineSpacing: Double { didSet { save("lineSpacing", lineSpacing) } }
    var serverURL: String { didSet { save("serverURL", serverURL) } }
    var autoOpenCameraOnFloat: Bool { didSet { save("autoOpenCameraOnFloat", autoOpenCameraOnFloat) } }
    var cameraShortcutName: String { didSet { save("cameraShortcutName", cameraShortcutName) } }
    var cameraQuality: CameraQuality { didSet { save("cameraQuality", cameraQuality.rawValue) } }
    var cameraCodec: CameraCodec { didSet { save("cameraCodec", cameraCodec.rawValue) } }
    var mirrorFrontCamera: Bool { didSet { save("mirrorFrontCamera", mirrorFrontCamera) } }
    var cameraCountdown: Int { didSet { save("cameraCountdown", cameraCountdown) } }
    var overlayCenterX: Double { didSet { save("overlayCenterX", overlayCenterX) } }
    var overlayCenterY: Double { didSet { save("overlayCenterY", overlayCenterY) } }
    var overlayWidthFrac: Double { didSet { save("overlayWidthFrac", overlayWidthFrac) } }
    var overlayHeight: Double { didSet { save("overlayHeight", overlayHeight) } }
    var overlayOpacity: Double { didSet { save("overlayOpacity", overlayOpacity) } }
    var preferBuiltInCamera: Bool { didSet { save("preferBuiltInCamera", preferBuiltInCamera) } }

    var fontSizePreset: FontSizePreset {
        get { FontSizePreset.nearest(to: fontSize) }
        set { fontSize = newValue.points }
    }

    var scrollSpeedPreset: ScrollSpeedPreset {
        get { ScrollSpeedPreset.nearest(to: autoSpeed) }
        set { autoSpeed = newValue.charsPerMinute }
    }

    @ObservationIgnored private let defaults = UserDefaults.standard

    private init() {
        let d = UserDefaults.standard
        fontSize = d.object(forKey: "fontSize") as? Double ?? FontSizePreset.medium.points
        readingLine = d.object(forKey: "readingLine2") as? Double ?? 0.04
        shape = WindowShape(rawValue: d.string(forKey: "shape") ?? "") ?? .ticker
        mode = FollowMode(rawValue: d.string(forKey: "mode") ?? "") ?? .voice
        autoSpeed = d.object(forKey: "autoSpeed") as? Double ?? ScrollSpeedPreset.medium.charsPerMinute
        language = SpeechLanguage(rawValue: d.string(forKey: "speechLanguage") ?? "") ?? .chinese
        onDeviceOnly = d.object(forKey: "onDeviceOnly") as? Bool ?? true
        tiltSensitivity = d.object(forKey: "tiltSensitivity") as? Double ?? 1
        tiltReversed = d.object(forKey: "tiltReversed") as? Bool ?? false
        tiltInVoice = d.object(forKey: "tiltInVoice") as? Bool ?? false
        voiceCommands = d.object(forKey: "voiceCommands") as? Bool ?? true
        dimSpoken = d.object(forKey: "dimSpoken") as? Bool ?? true
        margin = d.object(forKey: "margin") as? Double ?? 18
        lineSpacing = d.object(forKey: "lineSpacing") as? Double ?? 1.28
        serverURL = d.string(forKey: "serverURL") ?? ""
        autoOpenCameraOnFloat = d.object(forKey: "autoOpenCameraOnFloat") as? Bool ?? true
        cameraShortcutName = d.string(forKey: "cameraShortcutName") ?? "打开相机"
        cameraQuality = CameraQuality(rawValue: d.string(forKey: "cameraQuality") ?? "") ?? .uhd60
        cameraCodec = CameraCodec(rawValue: d.string(forKey: "cameraCodec") ?? "") ?? .hevc
        mirrorFrontCamera = d.object(forKey: "mirrorFrontCamera") as? Bool ?? false
        cameraCountdown = d.object(forKey: "cameraCountdown") as? Int ?? 0
        overlayCenterX = d.object(forKey: "overlayCenterX") as? Double ?? 0.5
        overlayCenterY = d.object(forKey: "overlayCenterY") as? Double ?? 0.28
        overlayWidthFrac = d.object(forKey: "overlayWidthFrac") as? Double ?? 0.88
        overlayHeight = d.object(forKey: "overlayHeight") as? Double ?? 190
        overlayOpacity = d.object(forKey: "overlayOpacity") as? Double ?? 0.68
        preferBuiltInCamera = d.object(forKey: "preferBuiltInCamera") as? Bool ?? true
    }

    private func save(_ key: String, _ value: Any) {
        defaults.set(value, forKey: key)
    }
}
