import MagpieCore
import SwiftUI

@main
struct MagpieReaderApp: App {
    var body: some Scene {
        WindowGroup {
            Text("Magpie Reader \(MagpieCore.version)")
                .padding()
        }
    }
}
