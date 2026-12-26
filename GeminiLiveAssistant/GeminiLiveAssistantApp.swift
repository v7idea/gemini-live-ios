import SwiftUI
import UIKit

@main
struct GeminiLiveAssistantApp: App {
    @StateObject private var viewModel = MainViewModel()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            MainScreen(viewModel: viewModel)
                .onChange(of: scenePhase) { newPhase in
                    if newPhase == .active {
                        viewModel.onAppForegrounded()
                    } else if newPhase == .inactive || newPhase == .background {
                        // 當使用者切換至背景或準備向上滑掉 App 時，立即將對話紀錄同步寫入本機
                        viewModel.onAppBackgroundedOrTerminating()
                    }
                }
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.willTerminateNotification)) { _ in
                    viewModel.onAppBackgroundedOrTerminating()
                }
        }
    }
}
