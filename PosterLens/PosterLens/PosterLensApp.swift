import SwiftUI

@main
struct PosterLensApp: App {
    @StateObject private var dataStore = DataStore()
    @StateObject private var onboardingManager = OnboardingManager()
    @State private var showOnboarding = false
    @StateObject private var updateChecker = AppUpdateChecker()
    @Environment(\.scenePhase) private var scenePhase

    init() {
        // Must run before the first OpenAI/Perplexity request.
        LLMProxy.configureAppCheck()
    }
    
    private var updateRequired: Binding<Bool> {
        Binding(
            get: { if case .required = updateChecker.prompt { return true } else { return false } },
            set: { _ in }  // can't be dismissed
        )
    }

    private var updateAvailable: Binding<Bool> {
        Binding(
            get: { if case .available = updateChecker.prompt { return true } else { return false } },
            set: { _ in }  // the alert's buttons decide what happens
        )
    }

    var body: some Scene {
        WindowGroup {
            ZStack {
                ContentView()
                    .environmentObject(dataStore)
                    .environmentObject(onboardingManager)
                    .onAppear {
                        #if DEBUG
                        // Screenshot demo data: launch with -PLDemoScans YES
                        DemoData.seedIfRequested(dataStore: dataStore, onboarding: onboardingManager)
                        #endif

                        // Check if we need to show onboarding
                        showOnboarding = onboardingManager.showOnboarding
                    }
                
                // Show onboarding as a fullscreen cover when needed
                if showOnboarding {
                    OnboardingView(isPresented: $showOnboarding)
                        .environmentObject(onboardingManager)
                        .transition(.opacity)
                        .zIndex(1) // Ensure it appears on top
                }
            }
            .animation(.easeInOut, value: showOnboarding)
            // Update prompts, driven by MIN_APP_VERSION / LATEST_APP_VERSION on the server
            .task { await updateChecker.check() }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active { Task { await updateChecker.check() } }
            }
            .fullScreenCover(isPresented: updateRequired) {
                if case .required(let message) = updateChecker.prompt {
                    UpdateRequiredView(message: message)
                }
            }
            .alert("Update available", isPresented: updateAvailable) {
                Button("Update") {
                    updateChecker.hideAvailable()
                    UIApplication.shared.open(AppUpdateChecker.appStoreURL)
                }
                Button("Not now", role: .cancel) { updateChecker.dismissAvailable() }
            } message: {
                if case .available(let message) = updateChecker.prompt {
                    Text(message)
                }
            }
            .preferredColorScheme(.light) // Force light mode throughout the app
        }
    }
}
