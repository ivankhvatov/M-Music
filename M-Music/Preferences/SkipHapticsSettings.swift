/// The key of the "Haptic feedback on skip" preference, which `AppearanceSettingsView` sets and the
/// player's progress bar (`TimingIndicator`) follows. On while unset.
enum SkipHapticsSettings {
    enum Keys {
        static let isEnabled = "player.skipHaptics"
    }
}
