// SwiftLinuxApp.swift
// App entry point.

import SwiftUI
import Foundation

@main
struct SwiftLinuxApp: App {
    @StateObject private var store = VMStore()

    init() {
        // Writing to a socket the peer closed must not kill the app (NAT networking).
        signal(SIGPIPE, SIG_IGN)
        // Machines can run on the WebAssembly engine with its JIT (in WebKit).
        if JITEngine.isAvailable {
            VMSession.remoteEngineFactory = { JITEngine() }
        }
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(store)
        }
    }
}

extension Notification.Name {
    static let swiftLinuxToggleKeyboard = Notification.Name("SwiftLinuxToggleKeyboard")
    static let swiftLinuxToggleDisplayKeyboard = Notification.Name("SwiftLinuxToggleDisplayKeyboard")
}
