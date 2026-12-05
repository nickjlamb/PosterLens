import SwiftUI

/// Full-screen, non-dismissible: shown when the server says this build is too old.
struct UpdateRequiredView: View {
    let message: String
    @Environment(\.openURL) private var openURL

    var body: some View {
        VStack(spacing: 24) {
            Spacer()
            Image(systemName: "arrow.down.app.fill")
                .font(.system(size: 64))
                .foregroundStyle(.tint)
                .accessibilityHidden(true)
            Text("Please update PosterLens")
                .font(.title2.bold())
                .multilineTextAlignment(.center)
            Text(message)
                .font(.body)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Spacer()
            Button {
                openURL(AppUpdateChecker.appStoreURL)
            } label: {
                Text("Update on the App Store")
                    .font(.headline)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
            }
            .buttonStyle(.borderedProminent)
        }
        .padding(32)
        .interactiveDismissDisabled()
    }
}

#Preview {
    UpdateRequiredView(message: "This version of PosterLens is no longer supported. Please update to keep scanning and summarising posters.")
}
