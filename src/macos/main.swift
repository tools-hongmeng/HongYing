import AppKit
import Darwin

signal(SIGPIPE,SIG_IGN)
let app=NSApplication.shared
let delegate=MirrorApp()
app.delegate=delegate
app.setActivationPolicy(.regular)
app.run()
