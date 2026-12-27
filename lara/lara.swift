import SwiftUI
import Darwin

var weonadebugbuild_pjbweouttahereexclamationmark: Bool = false
var gAutorunMode: Bool = false

@main
struct GravitationPortApp: App {
    init() {
        globallogger.capture()
    }

    var body: some Scene {
        WindowGroup {
            GravitationPortView()
        }
    }
}

extension String: @retroactive Error {}
