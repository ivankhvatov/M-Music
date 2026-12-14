//
//  AppearanceSettingsView.swift
//  M-Music
//
//  Created by Ivan on 09.09.2026.
//

import SwiftUI

struct AppearanceSettingsView: View {
    @AppStorage("library.separateReleaseTypes") private var separateReleaseTypesEnabled = false
    @AppStorage("library.groupReleaseVersions") private var groupReleaseVersionsEnabled = false
    @AppStorage(ArtworkSettings.Keys.useAlbumCoverForSongs) private var useAlbumCoverForSongs = true
    @AppStorage("library.playlistsDisplayStyle") private var playlistsDisplayStyleStorage = LibraryDisplayStyle.grid.storageKey
    @AppStorage("library.albumsDisplayStyle") private var albumsDisplayStyleStorage = LibraryDisplayStyle.grid.storageKey
    @AppStorage(AudioInfoDisplaySettings.Keys.isEnabled) private var showAudioInfo = false
    @AppStorage(ShowAlbumSettings.Keys.isEnabled) private var showAlbum = false
    @AppStorage(SkipHapticsSettings.Keys.isEnabled) private var skipHaptics = true
    @AppStorage(OfflineModeSettings.Keys.showUnavailableInLists) private var showUnavailableInLists = true
    @AppStorage(OfflineModeSettings.Keys.showUnavailableInAlbums) private var showUnavailableInAlbums = true
    @AppStorage(OfflineModeSettings.Keys.showUnavailableInPlaylists) private var showUnavailableInPlaylists = true

    @AppStorage(HomeContentSettings.Keys.order) private var homeOrderStorage = ""
    @AppStorage(HomeContentSettings.Keys.disabled) private var homeDisabledStorage = ""
    @AppStorage(HomeContentSettings.Keys.randomGenreCount) private var randomGenreCount = 0
    @AppStorage(GenreTranslationSettings.Keys.isEnabled) private var translateGenres = false
    @AppStorage(SearchBarPosition.storageKey) private var searchBarPositionStorage = SearchBarPosition.top.stored
    @AppStorage(ArtworkBackgroundStyle.storageKey) private var backgroundStyleStorage = ArtworkBackgroundStyle.average.stored
    @State private var isHomeContentExpanded = false

    private var backgroundStyle: Binding<ArtworkBackgroundStyle> {
        Binding(
            get: { ArtworkBackgroundStyle(stored: backgroundStyleStorage) },
            set: { backgroundStyleStorage = $0.stored }
        )
    }

    private var searchBarPosition: Binding<SearchBarPosition> {
        Binding(
            get: { SearchBarPosition(stored: searchBarPositionStorage) },
            set: { searchBarPositionStorage = $0.stored }
        )
    }

    private var homeOrder: [HomeCarouselKind] { HomeContentSettings.order(from: homeOrderStorage) }

    private func homeCarouselEnabled(_ kind: HomeCarouselKind) -> Binding<Bool> {
        Binding(
            get: { !HomeContentSettings.disabled(from: homeDisabledStorage).contains(kind) },
            set: { isOn in
                var off = HomeContentSettings.disabled(from: homeDisabledStorage)
                if isOn { off.remove(kind) } else { off.insert(kind) }
                homeDisabledStorage = HomeContentSettings.encode(HomeCarouselKind.allCases.filter(off.contains))
            }
        )
    }

    private func moveHomeCarousels(from source: IndexSet, to destination: Int) {
        var order = homeOrder
        order.move(fromOffsets: source, toOffset: destination)
        homeOrderStorage = HomeContentSettings.encode(order)
    }

    private var playlistsDisplayStyle: Binding<LibraryDisplayStyle> {
        Binding(
            get: { LibraryDisplayStyle(storageKey: playlistsDisplayStyleStorage) },
            set: { playlistsDisplayStyleStorage = $0.storageKey }
        )
    }
    private var albumsDisplayStyle: Binding<LibraryDisplayStyle> {
        Binding(
            get: { LibraryDisplayStyle(storageKey: albumsDisplayStyleStorage) },
            set: { albumsDisplayStyleStorage = $0.storageKey }
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            List {
                Section {
                    Toggle("Separate artist's release types", isOn: $separateReleaseTypesEnabled)
                    Toggle("Group release versions", isOn: $groupReleaseVersionsEnabled)
                    Toggle("Use album cover for songs", isOn: $useAlbumCoverForSongs)
                        .onChange(of: useAlbumCoverForSongs) { ListArtwork.shared.settingChanged() }
                    Picker("Display playlists as", selection: playlistsDisplayStyle) {
                        ForEach(LibraryDisplayStyle.allCases, id: \.self) { style in
                            Text(style.rawValue).tag(style)
                        }
                    }
                    .pickerStyle(.menu)
                    Picker("Display albums as", selection: albumsDisplayStyle) {
                        ForEach(LibraryDisplayStyle.allCases, id: \.self) { style in
                            Text(style.rawValue).tag(style)
                        }
                    }
                    .pickerStyle(.menu)
                } header: {
                    Text("Library")
                } footer: {
                    Text("Separate artist's release types shows an artist's albums, EPs, singles, and other release types as separate rows instead of one grid; artists with only one release type are unaffected. Group release versions collapses multiple versions of the same album (e.g. a Deluxe or Remastered edition) down to just the plain edition, or the one with the shortest version name if there's no plain edition — except when Albums is filtered to Favorite only.")
                }
                Section {
                    Picker("Background color", selection: backgroundStyle) {
                        ForEach(ArtworkBackgroundStyle.allCases, id: \.self) { style in
                            Text(style.rawValue).tag(style)
                        }
                    }
                    .pickerStyle(.menu)
                } header: {
                    Text("Albums & playlists")
                } footer: {
                    Text("Average blends all the artwork's colors. Dominant takes the color that covers most of the artwork and makes it richer. Prominent takes the most common color apart from near-black and near-white. The color is then darkened in Dark Mode and lightened in Light Mode. Plain is black in Dark Mode and white in Light Mode.")
                }
                Section {
                    DisclosureGroup("Home page content", isExpanded: $isHomeContentExpanded) {
                        // Edit mode on just these rows shows the drag handles for reordering.
                        ForEach(homeOrder) { kind in
                            if kind == .randomGenres {
                                // A number of carousels rather than an on/off switch.
                                Stepper(value: $randomGenreCount, in: HomeContentSettings.randomGenreRange) {
                                    HStack {
                                        Text(kind.title)
                                        Spacer()
                                        Text("\(randomGenreCount)")
                                            .foregroundStyle(.secondary)
                                            .monospacedDigit()
                                    }
                                }
                            } else {
                                Toggle(kind.title, isOn: homeCarouselEnabled(kind))
                            }
                        }
                        .onMove(perform: moveHomeCarousels)
                        .environment(\.editMode, .constant(.active))
                    }
                } header: {
                    Text("Home")
                } footer: {
                    Text("Choose which carousels the Home page shows and drag to reorder them. Random genres shows the chosen number of carousels, each with albums of a different random genre.")
                }
                Section {
                    Picker("Search bar", selection: searchBarPosition) {
                        ForEach(SearchBarPosition.allCases, id: \.self) { position in
                            Text(position.rawValue).tag(position)
                        }
                    }
                    .pickerStyle(.menu)
                } header: {
                    Text("Search")
                } footer: {
                    Text("Top puts the search field under the title. Bottom uses the system search field in the tab bar.")
                }
                Section {
                    Toggle("Translate genres", isOn: $translateGenres)
                        .onChange(of: translateGenres) { _, isOn in
                            if !isOn { GenreLocalizer.shared.clearTranslations() }
                        }
                } header: {
                    Text("Genres")
                } footer: {
                    Text("Shows genres in the app language. Common genres use a built-in list; any other genre is translated once on this device and remembered, so it isn't translated again.")
                }
                Section {
                    Toggle("Show audio info", isOn: $showAudioInfo)
                    Toggle("Show album", isOn: $showAlbum)
                    Toggle("Haptic feedback on skip", isOn: $skipHaptics)
                } header: {
                    Text("Player")
                } footer: {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Shows the current playback source, codec, and bitrate (or bit depth/sample rate for a lossless codec) below the artist name in the expanded Now Playing view.")
                        Text("Show album adds the album's title after the artist name in the expanded Now Playing view, separated by a dot.")
                        Text("Haptic feedback on skip is the tap felt when you skip or restart a song. Dragging the progress bar to either end is felt either way.")
                    }
                }
                Section {
                    Toggle("Show unavailable in lists", isOn: $showUnavailableInLists)
                    Toggle("Show unavailable in albums", isOn: $showUnavailableInAlbums)
                    Toggle("Show unavailable in playlists", isOn: $showUnavailableInPlaylists)
                } header: {
                    Text("Offline mode")
                } footer: {
                    Text("When offline, controls whether content you haven't downloaded is shown dimmed (on) or hidden entirely (off): songs in Songs, fully-downloaded playlists/albums/artists in their list screens, and individual tracks inside an album or playlist.")
                }
            }
            .navigationTitle("Appearance")
        }
        .toolbar {
        }
    }
}

#Preview {
    NavigationStack {
        AppearanceSettingsView()
    }
}
