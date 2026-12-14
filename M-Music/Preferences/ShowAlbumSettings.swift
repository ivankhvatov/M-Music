/// The key of the "Show album" preference, which `AppearanceSettingsView` sets and the expanded
/// player's artist line (`PlayerTrackTitle`) follows. Off while unset.
enum ShowAlbumSettings {
    enum Keys {
        static let isEnabled = "player.showAlbum"
    }
}
