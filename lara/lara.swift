import SwiftUI
import Darwin

var weonadebugbuild_pjbweouttahereexclamationmark: Bool = false
var gAutorunMode: Bool = false

@main
struct AniTimeProbeApp: App {
    init() {
        globallogger.capture()
    }

    var body: some Scene {
        WindowGroup {
            AniTimeProbeView()
        }
    }
}

extension String: @retroactive Error {}
