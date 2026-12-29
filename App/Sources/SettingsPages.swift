import SwiftUI

/// Facts about the app shown on "Über Rewynd".
enum AppInfo {
    static let repository = URL(string: "https://github.com/raddatzk/rewynd")!
    /// The privacy policy, in English.
    static let privacyPolicy = URL(string: "https://github.com/raddatzk/rewynd/blob/main/PRIVACY.md")!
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
                    Text("Do it once, watch it as often as you like.")
                        .foregroundStyle(Theme.textSecondary)
                }
                .padding(.vertical, 4)
                LabeledContent("Version", value: AppInfo.version)
            }
            Section {
                Label("Rewynd works only on your devices: no account, no cloud, no analytics. The picture goes straight from the iPhone to the iPad, and into Photos only when you save it.",
                      systemImage: "lock.fill")
                Link(destination: AppInfo.privacyPolicy) {
                    Label("Privacy Policy", systemImage: "hand.raised")
                }
            } header: {
                Text("Privacy")
            }
            Section {
                LabeledContent("Licence", value: AppInfo.license)
                Link(destination: AppInfo.repository) {
                    Label("Source Code on GitHub", systemImage: "chevron.left.forwardslash.chevron.right")
                }
                Text("Rewynd uses only Apple's frameworks, no third-party libraries.")
                    .foregroundStyle(Theme.textSecondary)
            } header: {
                Text("Source Code and Licence")
            }
        }
        .navigationTitle("About Rewynd")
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
                    LabeledContent("Test cameras", value: "\(model.testCameraCount)")
                }
            } footer: {
                Text("Generates test pictures on this device, to see the grid without more cameras.")
            }
            Section {
                Button("Show Welcome on Next Launch") { hasSeenWelcome = false }
                    .disabled(!hasSeenWelcome)
            } footer: {
                Text("As on first launch, without reinstalling the app.")
            }
        }
        .navigationTitle("For Developers")
        .navigationBarTitleDisplayMode(.inline)
    }
}
