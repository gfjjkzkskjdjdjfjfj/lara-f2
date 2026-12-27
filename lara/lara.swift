import SwiftUI
import Darwin

var weonadebugbuild_pjbweouttahereexclamationmark: Bool = false
var gAutorunMode: Bool = false

@main
struct GravitationProbeApp: App {
    init() {
        globallogger.capture()
    }

    var body: some Scene {
        WindowGroup {
            GravitationProbeView()
        }
    }
}

extension String: @retroactive Error {}
