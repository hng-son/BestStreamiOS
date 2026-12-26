import SwiftUI

@main
struct CloudPhoneApp: App {
    @StateObject private var vm = AppViewModel()
    @Environment(\.scenePhase) private var scenePhase
    @State private var wasInBackground = false

    var body: some Scene {
        WindowGroup {
            ZStack(alignment: .top) {
                switch vm.screen {
                case .accounts:
                    AccountsView(vm: vm)
                case .fullscreen:
                    if let dev = vm.focusedDevice {
                        FullscreenView(vm: vm, device: dev)
                    } else {
                        WallView(vm: vm)
                    }
                case .wall:
                    WallView(vm: vm)
                }

                if !vm.toastText.isEmpty {
                    Text(vm.toastText)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(CPTheme.text)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .background(CPTheme.surface)
                        .overlay(Capsule().stroke(vm.toastColor, lineWidth: 1))
                        .clipShape(Capsule())
                        .padding(.top, 10)
                        .allowsHitTesting(false)
                }
            }
            .preferredColorScheme(.dark)
            .onAppear {
                vm.boot()
            }
            .onChange(of: scenePhase) { phase in
                if phase == .background {
                    wasInBackground = true
                    LowLatencyAudioEngine.shared.resetTiming()
                } else if phase == .active {
                    // ONLY reset/resume when returning from actual background (lock screen / app switch)!
                    // NEVER interrupt or flush live video/audio on `.inactive` (iOS notification banners / volume HUD)!
                    if wasInBackground {
                        wasInBackground = false
                        LowLatencyAudioEngine.shared.resumeIfEnabled()
                        StreamSessionPool.shared.ensureAllAliveOnResume()
                        Task {
                            await vm.syncPersonalDevice(explicitToken: nil, silent: true)
                        }
                    }
                }
            }
        }
    }
}
