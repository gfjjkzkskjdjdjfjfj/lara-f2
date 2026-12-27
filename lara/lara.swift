import SwiftUI
import Darwin

var weonadebugbuild_pjbweouttahereexclamationmark: Bool = false
var gAutorunMode: Bool = false

@main
struct AniTimePortApp: App {
    init() {
        globallogger.capture()
    }

    var body: some Scene {
        WindowGroup {
            AniTimePortView()
        }
    }
}

extension String: @retroactive Error {}
