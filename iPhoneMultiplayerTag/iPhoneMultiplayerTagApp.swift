import SwiftUI

@main
struct iPhoneMultiplayerTagApp: App {
    var body: some Scene {
        WindowGroup {
            if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil {
                ContentView()
            } else {
                Color.clear
            }
        }
    }
}
