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
    @AppStorage("hasSeenWelcome") private var hasSeenWelcome = false

    var body: some View {
        switch role {
        case nil where !hasSeenWelcome:
            WelcomeScreen { hasSeenWelcome = true }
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
    @State private var showsWelcome = false

    var body: some View {
        VStack(spacing: 32) {
            VStack(spacing: 8) {
                Text("Rewynd")
                    .font(.largeTitle.bold())
                Text("Do it once, watch it as often as you like.")
                    .foregroundStyle(.secondary)
            }
            ViewThatFits {
                HStack(spacing: 20) { buttons }
                VStack(spacing: 20) { buttons }
            }
            .frame(maxWidth: 720)
            Button {
                showsWelcome = true
            } label: {
                Label("How It Works", systemImage: "questionmark.circle")
                    .font(.subheadline.weight(.semibold))
            }
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.background)
        .fullScreenCover(isPresented: $showsWelcome) {
            WelcomeScreen { showsWelcome = false }
        }
    }

    @ViewBuilder private var buttons: some View {
        RoleButton(title: "Camera", subtitle: "Films you", systemImage: "video.fill") { role = .camera }
        RoleButton(title: "Monitor", subtitle: "Watch yourself here", systemImage: "play.rectangle.fill") { role = .monitor }
    }
}

private struct RoleButton: View {
    var title: LocalizedStringKey
    var subtitle: LocalizedStringKey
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
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: 24))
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
