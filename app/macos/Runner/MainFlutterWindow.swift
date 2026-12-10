import Cocoa
import FlutterMacOS

class MainFlutterWindow: NSWindow {
  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()

    self.styleMask.insert(.fullSizeContentView)
    self.titlebarAppearsTransparent = true
    self.titleVisibility = .hidden
    self.isMovableByWindowBackground = false
    self.minSize = NSSize(width: 520, height: 580)
    self.title = "GrassBag"

    let isDarkSystem = NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    self.backgroundColor = isDarkSystem
      ? NSColor(srgbRed: 0.098, green: 0.129, blue: 0.188, alpha: 1.0)
      : NSColor(srgbRed: 0.929, green: 0.957, blue: 0.984, alpha: 1.0)

    self.contentViewController = flutterViewController

    if !self.setFrameUsingName("GrassBagMainWindow") {
      let screenFrame = (self.screen ?? NSScreen.main)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
      let targetW = min(1220.0, max(920.0, screenFrame.width * 0.80))
      let targetH = min(820.0, max(640.0, screenFrame.height * 0.82))
      let originX = screenFrame.origin.x + (screenFrame.width - targetW) * 0.5
      let originY = screenFrame.origin.y + (screenFrame.height - targetH) * 0.5
      self.setFrame(NSRect(x: originX, y: originY, width: targetW, height: targetH), display: true)
    }
    self.setFrameAutosaveName("GrassBagMainWindow")

    RegisterGeneratedPlugins(registry: flutterViewController)
    GrassBagMacBridge.shared.attach(to: flutterViewController, window: self)

    super.awakeFromNib()
  }
}
