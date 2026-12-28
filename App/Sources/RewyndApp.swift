import SwiftUI

@main
struct RewyndApp: App {
    var body: some Scene {
        WindowGroup {
            RootView()
                .preferredColorScheme(.dark)
        }
    }
}

enum Role: Hashable {
    case camera
    case monitor
}

struct RootView: View {
    @State private var role: Role?

    var body: some View {
        switch role {
        case nil:
            RolePicker(role: $role)
        case .camera:
            CameraScreen { role = nil }
        case .monitor:
            MonitorScreen { role = nil }
        }
    }
}

struct RolePicker: View {
    @Binding var role: Role?

    var body: some View {
        VStack(spacing: 32) {
            VStack(spacing: 8) {
                Text("Rewynd")
                    .font(.largeTitle.bold())
                Text("Einmal machen, beliebig oft ansehen.")
                    .foregroundStyle(.secondary)
            }
            ViewThatFits {
                HStack(spacing: 20) { buttons }
                VStack(spacing: 20) { buttons }
            }
            .frame(maxWidth: 720)
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black)
    }

    @ViewBuilder private var buttons: some View {
        RoleButton(title: "Kamera", subtitle: "Filmt und sendet", systemImage: "video.fill") { role = .camera }
        RoleButton(title: "Monitor", subtitle: "Zeigt zeitversetzt", systemImage: "play.rectangle.fill") { role = .monitor }
    }
}

private struct RoleButton: View {
    var title: String
    var subtitle: String
    var systemImage: String
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 12) {
                Image(systemName: systemImage)
                    .font(.system(size: 44))
                Text(title)
                    .font(.title2.bold())
                Text(subtitle)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, minHeight: 180)
            .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 24))
        }
        .buttonStyle(.plain)
    }
}

/// Keeps the screen on while a role is active, so nobody has to touch the device.
struct KeepAwake: ViewModifier {
    func body(content: Content) -> some View {
        content
            .onAppear { UIApplication.shared.isIdleTimerDisabled = true }
            .onDisappear { UIApplication.shared.isIdleTimerDisabled = false }
    }
}

extension View {
    func keepAwake() -> some View { modifier(KeepAwake()) }
}
