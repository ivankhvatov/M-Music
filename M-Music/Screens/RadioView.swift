//
//  RadioView.swift
//  M-Music
//
//  Created by Ivan on 04.07.2026.
//

import SwiftUI
import UIKit

struct RadioView: View {
    @State private var stations: [InternetRadioStation] = []
    @State private var isLoading = false
    @State private var loadError: String?
    @State private var hasLoadedOnce = false
    /// Why the last "Delete station" failed, shown in an alert.
    @State private var deleteError: String?
    @Environment(\.displayScale) private var displayScale
    /// Where the user last was in the station list, to warm around on resume — see `onAppResume`.
    @State private var lastSeen = LastSeenIndex()

    private let client = SubsonicClient.shared

    var body: some View {
        NavigationStack {
            Group {
                if !client.isConfigured {
                    disconnectedContent
                } else if isLoading {
                    ProgressView()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let loadError {
                    Text(loadError)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 16)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if stations.isEmpty {
                    Text("No radio stations found.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    stationsList
                }
            }
            .onAppResume { warmAround(lastSeen.index) }
            .navigationTitle("Radio")
            .screenOnStack()
            .toolbar {
                editButton
                SettingsToolbarItem()
            }
        }
        .environment(\.appTab, AppNavigation.radioTab)
        .alert("Couldn't delete the station", isPresented: Binding(
            get: { deleteError != nil },
            set: { if !$0 { deleteError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(deleteError ?? "")
        }
        .task { await refresh() }
    }

    /// UIKit's list rather than SwiftUI's — see `NativeList`. It watches for the playing station
    /// itself.
    private var stationsList: some View {
        NativeList(
            items: stations,
            id: { $0.id.raw },
            row: { station in
                .media(MediaRows.station(
                    station, isPlaying: PlayerManager.shared.currentRadioStation?.id == station.id,
                    displayScale: displayScale
                ))
            },
            onRowAppear: { index in
                lastSeen.index = index
                warmAround(index)
            },
            onSelect: { PlayerManager.shared.playRadio($0) },
            menu: { menu(for: $0) }
        )
        .ignoresSafeArea()
    }

    /// A station's menu: deleting it, once confirmed.
    private func menu(for station: InternetRadioStation) -> [UIMenuElement] {
        [UIAction(
            title: String(localized: "Delete station"), image: UIImage(systemName: "trash"), attributes: .destructive
        ) { action in
            UIAlertController.confirm(
                String(localized: "Delete the station from the library?"),
                with: String(localized: "Delete"), from: action.sender
            ) { delete(station) }
        }]
    }

    /// Warms the artwork of the stations around `index` — a row appeared, or the app resumed.
    private func warmAround(_ index: Int) {
        let requests = ImageWarmer.neighbors(of: index, in: stations, count: ImageWarmer.scrollAheadCount)
            .compactMap { station in
                station.coverArt.map { MediaRows.stationArtwork($0, displayScale: displayScale) }
            }
        guard !requests.isEmpty else { return }
        Task { await ImageWarmer.shared.warmAhead(requests, source: "radio") }
    }

    /// Removes `station` from the server's library, then from the list, stopping it if it's the one
    /// playing — only once the server has confirmed it, so a failure (offline, or a user without
    /// admin rights) leaves the row and its playback in place.
    private func delete(_ station: InternetRadioStation) {
        Task {
            do {
                try await client.deleteInternetRadioStation(id: station.id.raw)
                PlayerManager.shared.stopRadio(ifPlaying: station.id)
                stations.removeAll { $0.id == station.id }
            } catch {
                deleteError = error.localizedDescription
            }
        }
    }

    private var disconnectedContent: some View {
        VStack(spacing: 16) {
            Text("Connect to your Navidrome server to get started")
                .font(.title3)
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 32)

            NavigationLink(destination: LazyDestination { ServerSettingsView() }) {
                Text("Connect")
                    .fontWeight(.semibold)
                    .foregroundStyle(.white)
                    .padding(.horizontal, 24)
                    .padding(.vertical, 10)
                    .background(Color.red)
                    .clipShape(Capsule())
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .padding(.top, 120)
    }

    /// Only the very first load shows the spinner; later appearances revalidate quietly and only
    /// touch the displayed list if the server's answer actually differs (compared in
    /// `LibraryLoader`, off the main actor).
    private func refresh() async {
        guard client.isConfigured else {
            stations = []
            hasLoadedOnce = false
            return
        }
        if !hasLoadedOnce {
            isLoading = true
        }
        defer { isLoading = false }
        for await event in LibraryLoader.load(.radioStations(), shown: stations) {
            switch event {
            case .cached:
                break
            case .fresh(let fetched):
                loadError = nil
                isLoading = false
                hasLoadedOnce = true
                stations = fetched
            case .upToDate:
                loadError = nil
                isLoading = false
                hasLoadedOnce = true
            case .failed(let error):
                // Keep showing whatever's already on screen; only surface an error if there's
                // truly nothing to show.
                isLoading = false
                if stations.isEmpty {
                    loadError = error.localizedDescription
                }
            }
        }
    }

    @ToolbarContentBuilder
        private var editButton: some ToolbarContent {
            ToolbarItem(placement: .topBarTrailing) {
                Button {} label: {
                    Image(systemName: "pencil")
                        .foregroundStyle(Color.accentColor)
                }
            }
        }
}

#Preview {
    RadioView()
}
