//
//  CreateRadioStationAlerts.swift
//  M-Music
//

import SwiftUI

extension View {
    /// The "Add radio station" flow behind Library's plus button: a prompt for the name, stream
    /// URL and optional home page URL, then the station created on the server. An alert says why
    /// if the stream URL is missing or the server refuses. Set `isPresented` to start it.
    ///
    /// Nothing needs refreshing afterwards: the Radio tab reloads its stations on every appearance.
    func createRadioStationAlerts(isPresented: Binding<Bool>) -> some View {
        modifier(CreateRadioStationAlerts(isPresented: isPresented))
    }
}

private struct CreateRadioStationAlerts: ViewModifier {
    @Binding var isPresented: Bool

    @State private var name = ""
    @State private var streamURL = ""
    @State private var homepageURL = ""
    @State private var error: String?

    private let client = SubsonicClient.shared

    func body(content: Content) -> some View {
        content
            .alert("Add radio station", isPresented: $isPresented) {
                TextField("Station name", text: $name)
                TextField("Stream URL", text: $streamURL)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                TextField("Home page URL (optional)", text: $homepageURL)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button("Cancel", role: .cancel) { clearFields() }
                Button("Create") { create() }
            }
            .alert("Couldn't create the station", isPresented: Binding(
                get: { error != nil },
                set: { if !$0 { error = nil } }
            )) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(error ?? "")
            }
    }

    private func clearFields() {
        name = ""
        streamURL = ""
        homepageURL = ""
    }

    /// Creates the station from what was typed. Without a stream URL there's nothing to create,
    /// so it stops there; a blank name becomes "New Station N".
    private func create() {
        let typedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let stream = streamURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let homepage = homepageURL.trimmingCharacters(in: .whitespacesAndNewlines)
        clearFields()

        guard !stream.isEmpty else {
            error = String(localized: "Enter the station's stream URL.")
            return
        }
        Task {
            do {
                var name = typedName
                if name.isEmpty {
                    let existing = try await client.getInternetRadioStations()
                    name = Self.defaultName(avoiding: existing.map(\.name))
                }
                try await client.createInternetRadioStation(
                    streamUrl: stream, name: name, homepageUrl: homepage.isEmpty ? nil : homepage
                )
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    /// "New Station N" (localized) with the smallest N no existing station already uses,
    /// ignoring case.
    private static func defaultName(avoiding existing: [String]) -> String {
        let taken = Set(existing.map { $0.lowercased() })
        var number = 1
        while taken.contains(String(localized: "New Station \(number)").lowercased()) {
            number += 1
        }
        return String(localized: "New Station \(number)")
    }
}
