import SwiftUI
import Darwin

var weonadebugbuild_pjbweouttahereexclamationmark: Bool = false
var gAutorunMode: Bool = false

@main
struct IconTintPortApp: App {
    init() {
        globallogger.capture()
    }

    var body: some Scene {
        WindowGroup {
            IconTintPortView()
        }
    }
}

extension String: @retroactive Error {}
