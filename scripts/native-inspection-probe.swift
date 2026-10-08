import AppKit
import SwiftUI

// Standalone synthetic reproduction: no Winnel model, storage, clipboard, or permissions.
guard CommandLine.arguments.count == 2,
      ["--plain", "--group"].contains(CommandLine.arguments[1]) else {
    fputs("Usage: NativeInspectionProbe --plain|--group\n", stderr)
    exit(2)
}

struct ProbeView: View {
    let grouped: Bool
    var body: some View {
        VStack {
            if grouped {
                GroupBox("Probe group") { Text("Synthetic probe content") }
            } else {
                Text("Synthetic probe content")
            }
        }.padding(24).frame(width: 360, height: 180)
    }
}

@MainActor final class ProbeDelegate: NSObject, NSApplicationDelegate {
    private var window: NSWindow?
    func applicationDidFinishLaunching(_ notification: Notification) {
        let menu = NSMenu()
        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Quit Probe", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        menu.addItem(appItem)
        NSApp.mainMenu = menu

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 360, height: 180),
            styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "Native Inspection Probe"
        window.contentView = NSHostingView(rootView: ProbeView(grouped: CommandLine.arguments[1] == "--group"))
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        self.window = window
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        print("Native inspection probe: \(CommandLine.arguments[1]), policy \(NSApp.activationPolicy().rawValue)")
        fflush(stdout)
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

let app = NSApplication.shared
let delegate = ProbeDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
