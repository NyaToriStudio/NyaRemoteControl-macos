import AppKit

if CommandLine.arguments.contains("--update-hud") {
    runUpdateHudApp(arguments: CommandLine.arguments)
    exit(0)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
