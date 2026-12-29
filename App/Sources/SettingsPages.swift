import SwiftUI

/// Facts about the app shown on "Über Rewynd".
enum AppInfo {
    static let repository = URL(string: "https://github.com/raddatzk/rewynd")!
    /// The licence the source is published under (LICENSE in the repository).
    static let license = "MIT"

    static var version: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "\(short) (\(build))"
    }
}

/// Version, privacy, licence and where the source lives.
struct AboutView: View {
    var body: some View {
        Form {
            Section {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Rewynd").font(.title2.bold())
                    Text("Einmal machen, beliebig oft ansehen.")
                        .foregroundStyle(Theme.textSecondary)
                }
                .padding(.vertical, 4)
                LabeledContent("Version", value: AppInfo.version)
            }
            Section {
                Label("Rewynd arbeitet nur auf deinen Geräten: kein Konto, keine Cloud, keine Auswertung. Das Bild geht direkt vom iPhone zum iPad und nur dann in Fotos, wenn du es sicherst.",
                      systemImage: "lock.fill")
            } header: {
                Text("Datenschutz")
            }
            Section {
                LabeledContent("Lizenz", value: AppInfo.license)
                Link(destination: AppInfo.repository) {
                    Label("Quellcode auf GitHub", systemImage: "chevron.left.forwardslash.chevron.right")
                }
                Text("Rewynd nutzt nur Frameworks von Apple, keine Bibliotheken von Dritten.")
                    .foregroundStyle(Theme.textSecondary)
            } header: {
                Text("Quellcode und Lizenz")
            }
        }
        .navigationTitle("Über Rewynd")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// Tools for trying things out without more devices; kept out of the main settings.
struct DeveloperSettings: View {
    @Bindable var model: MonitorModel
    @AppStorage("hasSeenWelcome") private var hasSeenWelcome = false

    var body: some View {
        Form {
            Section {
                Stepper(value: Binding(get: { model.testCameraCount }, set: { model.setTestCameraCount($0) }),
                        in: 0...(model.testCameraCount + model.freeSlots)) {
                    LabeledContent("Testkameras", value: "\(model.testCameraCount)")
                }
            } footer: {
                Text("Erzeugt Testbilder auf diesem Gerät, um das Raster ohne weitere Kameras zu sehen.")
            }
            Section {
                Button("Willkommen beim nächsten Start zeigen") { hasSeenWelcome = false }
                    .disabled(!hasSeenWelcome)
            } footer: {
                Text("Wie beim ersten Start, ohne die App neu zu installieren.")
            }
        }
        .navigationTitle("Für Entwickler")
        .navigationBarTitleDisplayMode(.inline)
    }
}
