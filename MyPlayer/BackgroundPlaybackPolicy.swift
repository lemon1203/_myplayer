import Foundation

/// 后台行为拆成两个独立语义：
/// - keepBackgroundPlayback：允许播放/解码在桌面后台继续（不要求正在录制）。
/// - continueRecordingInBackground：只决定已经在手动录制的段是否允许后台继续；依赖后台播放保活，否则录制旁路拿不到帧。
enum BackgroundPlaybackPolicy {
    static let keepPlaybackKey = "keepBackgroundPlayback"
    static let continueRecordingKey = "continueRecordingInBackground"
    static let legacyKey = "bgRecord"
    private static let migrationKey = "backgroundPolicySplitMigratedV1"

    /// 启动最早阶段调用一次：旧 bgRecord=true 迁移为两个都开；旧 false/未设置迁移为两个都关。
    static func migrateLegacyDefaultsIfNeeded(_ defaults: UserDefaults = .standard) {
        guard !defaults.bool(forKey: migrationKey) else { return }
        let legacyEnabled = defaults.object(forKey: legacyKey) == nil ? false : defaults.bool(forKey: legacyKey)
        defaults.set(legacyEnabled, forKey: keepPlaybackKey)
        defaults.set(legacyEnabled, forKey: continueRecordingKey)
        defaults.set(true, forKey: migrationKey)
        defaults.removeObject(forKey: legacyKey)
    }

    static func keepPlaybackEnabled(_ defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: keepPlaybackKey)
    }

    /// 后台录制必须有后台播放/解码保活作为前提；无效组合按关闭处理。
    static func continueRecordingEnabled(_ defaults: UserDefaults = .standard) -> Bool {
        keepPlaybackEnabled(defaults) && defaults.bool(forKey: continueRecordingKey)
    }
}
