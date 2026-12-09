import SwiftUI

struct ListenBrainzSettingsView: View {
    @Bindable var scrobbler: ListenBrainzScrobbler
    @State private var token = ""

    var body: some View {
        Form {
            Section("ListenBrainz") {
                switch scrobbler.accountState {
                case .loggedOut:
                    loggedOut
                case .validatingToken:
                    LabeledContent("Account") {
                        HStack(spacing: 6) {
                            ProgressView()
                                .controlSize(.small)
                            Text("Checking the token…")
                        }
                    }
                case .loggedIn(let username):
                    loggedIn(username: username)
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 520)
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private var loggedOut: some View {
        SecureField("User token", text: $token)
            .onSubmit(logIn)
        LabeledContent {
            Button("Log In", action: logIn)
                .disabled(token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        } label: {
            Link("Find your token", destination: ListenBrainzClient.tokenPageURL)
        }
        if case .failed(let message) = scrobbler.connectionStatus {
            Text(message)
                .foregroundStyle(.red)
        }
    }

    @ViewBuilder
    private func loggedIn(username: String) -> some View {
        LabeledContent("Account") {
            HStack {
                Text(username)
                Button("Log Out") { scrobbler.logOut() }
            }
        }
        Toggle("Submit played tracks", isOn: $scrobbler.isEnabled)
        LabeledContent("Status") {
            HStack(spacing: 6) {
                Circle()
                    .fill(statusIndicator.color)
                    .frame(width: 8, height: 8)
                Text(statusIndicator.label)
            }
        }
        if case .failed(let message) = scrobbler.connectionStatus {
            Text(message)
                .foregroundStyle(.red)
        }
        if !scrobbler.pendingListens.isEmpty {
            Text(scrobbler.pendingListens.count == 1
                 ? "1 listen is waiting to be sent."
                 : "\(scrobbler.pendingListens.count) listens are waiting to be sent.")
                .foregroundStyle(.secondary)
        }
        singleLineRow("Playing now") {
            if let track = scrobbler.playingNow {
                trackText(artist: track.artist, title: track.title)
            } else {
                Text("Nothing")
            }
        }
        singleLineRow("Last submitted") {
            if let listen = scrobbler.lastListen {
                trackText(artist: listen.artist, title: listen.title)
                TimelineView(.periodic(from: .now, by: 30)) { _ in
                    Text("· \(listen.submittedAt, format: .relative(presentation: .named))")
                        .fixedSize()
                }
            } else {
                Text("Nothing yet")
            }
        }
    }

    /// A row whose value stays beside the label and is truncated, never wrapped below it.
    private func singleLineRow<Value: View>(_ label: String, @ViewBuilder value: () -> Value) -> some View {
        HStack(spacing: 4) {
            Text(label)
                .fixedSize()
            Spacer(minLength: 16)
            value()
                .lineLimit(1)
                .foregroundStyle(.secondary)
        }
    }

    private func trackText(artist: String, title: String) -> some View {
        Text("\(artist) – \(title)")
            .truncationMode(.tail)
    }

    private var statusIndicator: (color: Color, label: String) {
        guard scrobbler.isEnabled else { return (.gray, "Off") }
        switch scrobbler.connectionStatus {
        case .unchecked: return (.gray, "Not checked yet")
        case .connected: return (.green, "Connected")
        case .failed: return (.red, "Error")
        }
    }

    private func logIn() {
        scrobbler.logIn(token: token)
        token = ""
    }
}
