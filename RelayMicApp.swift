import SwiftUI

@main
struct RelayMicApp: App {
    @StateObject private var client = RelayMicClient()

    var body: some Scene {
        WindowGroup {
            ContentView(client: client)
        }
    }
}
