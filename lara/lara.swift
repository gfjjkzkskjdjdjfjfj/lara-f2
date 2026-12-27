import SwiftUI
import Darwin

var weonadebugbuild_pjbweouttahereexclamationmark: Bool = false
var gAutorunMode: Bool = false

@main
struct RebootProbeApp: App {
    init() {
        globallogger.capture()
    }

    var body: some Scene {
        WindowGroup {
            RebootProbeView()
        }
    }
}

extension String: @retroactive Error {}
