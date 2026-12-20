import SwiftUI

struct DriveSettingsView: View {
    private let drive = DriveUploads.shared
    @AppStorage(DriveSettings.uploadKey) private var upload = false
    @AppStorage(DriveSettings.clientIDKey) private var clientID = ""
    @AppStorage(DriveSettings.pathKey) private var path = DriveSettings.defaultPath
    @AppStorage(DriveSettings.screenKey) private var includeScreen = false
    @State private var secret = DriveSettings.clientSecret

    var body: some View {
        Form {
            Section("Google Drive") {
                Toggle("Upload calls to Google Drive", isOn: $upload)
                    .onChange(of: upload) { drive.retryPending() }
                TextField("Folder in Google Drive", text: $path, prompt: Text("Reprise"))
                Toggle("Include screen recordings", isOn: $includeScreen)
            }
            Section {
                TextField("OAuth Client ID", text: $clientID)
                    .disabled(drive.connected || drive.connecting)
                SecureField("Client Secret", text: $secret)
                    .disabled(drive.connected || drive.connecting)
                LabeledContent {
                    if drive.connecting {
                        ProgressView().controlSize(.small)
                        Button("Cancel") { drive.cancelConnect() }
                    } else if drive.connected {
                        Button("Disconnect") { drive.disconnect() }
                    } else {
                        Button("Connect Google Drive") { drive.connect(clientID: clientID, secret: secret) }
                            .disabled(clientID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                      || secret.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                } label: {
                    if drive.connecting { Text("Waiting for Google authorization…") }
                    else if drive.connected { Text("Connected") }
                    else { Text("Disconnected") }
                    if let message = drive.connectionMessage { Text(message) }
                }
            } header: {
                Text("Connection")
            } footer: {
                Text("Use a Google Cloud OAuth client of type Desktop app. The client secret stays in Keychain.")
                    .foregroundStyle(.secondary)
            }
            Section("Uploads") {
                LabeledContent {
                    Button("Retry Pending Uploads") { drive.retryPending() }
                        .disabled(!upload || !drive.connected || drive.pendingCount == 0)
                } label: {
                    Text(drive.status)
                    Text("Pending: \(drive.pendingCount)")
                }
            }
        }
        .formStyle(.grouped)
        .onAppear { drive.loadQueue() }
    }
}
