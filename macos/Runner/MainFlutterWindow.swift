import Cocoa
import FlutterMacOS

class MainFlutterWindow: NSWindow {
  private var remote = false
  private let zoomCursor = ZoomCursor()
  private var zoomArea = false

  private func syncCursor() {
    zoomCursor.update(overSurface: zoomArea, active: remote && isKeyWindow)
  }

  override func resignKey() {
    zoomCursor.restore()
    super.resignKey()
  }

  override func becomeKey() {
    super.becomeKey()
    if let view = contentView,
      !view.bounds.contains(view.convert(mouseLocationOutsideOfEventStream, from: nil))
    {
      zoomArea = false
    }
    syncCursor()
  }

  private var keys: FlutterMethodChannel!
  private var windows: FlutterMethodChannel!
  private var initial: [String: Any]?
  private var server: String?
  private static var children = [String: MainFlutterWindow]()
  private static weak var library: MainFlutterWindow?

  override func awakeFromNib() {
    Self.library = self
    setup()
    super.awakeFromNib()
    NotificationCenter.default.addObserver(
      self, selector: #selector(visibilityChanged),
      name: NSWindow.didChangeOcclusionStateNotification, object: self)
  }

  @objc private func visibilityChanged() {
    windows.invokeMethod("visibility", arguments: occlusionState.contains(.visible))
  }

  private func setup() {
    let controller = FlutterViewController()
    let windowFrame = frame
    contentViewController = controller
    setFrame(windowFrame, display: true)
    minSize = NSSize(width: 440, height: 360)
    tabbingMode = .disallowed
    RegisterGeneratedPlugins(registry: controller)
    let messenger = controller.engine.binaryMessenger
    keys = FlutterMethodChannel(name: "dev.hermesscreens/keys", binaryMessenger: messenger)
    keys.setMethodCallHandler { [weak self] call, result in
      let enabled = call.arguments as? Bool ?? false
      switch call.method {
      case "zoomCursor": self?.zoomArea = enabled
      case "active": self?.remote = enabled
      default:
        result(FlutterMethodNotImplemented)
        return
      }
      self?.syncCursor()
      result(nil)
    }
    let media = FlutterMethodChannel(name: "dev.hermesscreens/media", binaryMessenger: messenger)
    media.setMethodCallHandler { call, result in
      ScreenClipboard.handle(call, result, .general)
    }
    windows = FlutterMethodChannel(name: "dev.hermesscreens/windows", binaryMessenger: messenger)
    windows.setMethodCallHandler { [weak self] call, result in
      guard let self = self else {
        result(nil)
        return
      }
      switch call.method {
      case "visible":
        result(self.occlusionState.contains(.visible))
      case "initial":
        result(self.initial)
        self.initial = nil
      case "using":
        result(Self.children.values.contains(where: { $0.server == (call.arguments as? String) }))
      case "open":
        guard let config = call.arguments as? [String: Any], let id = config["id"] as? String else {
          result(false)
          return
        }
        _ = Self.openScreen(config: config, id: id)
        result(true)
      case "finish":
        result(nil)
        DispatchQueue.main.async { self.close() }
      default: result(FlutterMethodNotImplemented)
      }
    }
  }

  var viewerReady: Bool { remote }
  static func openScreen(config: [String: Any], id: String) -> MainFlutterWindow {
    if let existing = Self.children[id] {
      existing.deminiaturize(nil)
      existing.makeKeyAndOrderFront(nil)
      return existing
    }
    let child = MainFlutterWindow(
      contentRect: NSRect(x: 0, y: 0, width: 1060, height: 760),
      styleMask: [.titled, .resizable, .closable, .miniaturizable], backing: .buffered,
      defer: false)
    child.initial = config
    child.server = config["url"] as? String
    child.isReleasedWhenClosed = false
    child.isRestorable = false
    child.title = config["title"] as? String ?? "Hermes Screens"
    child.backgroundColor = .black
    child.setup()
    child.center()
    if let screen = Self.library?.screen {
      var p = child.frame
      p.size.width = min(p.width, screen.visibleFrame.width)
      p.size.height = min(p.height, screen.visibleFrame.height)
      let offset = CGFloat(Self.children.count % 6) * 24
      child.setFrame(
        child.constrainFrameRect(p.offsetBy(dx: offset, dy: -offset), to: screen), display: true
      )
    }
    Self.children[id] = child
    child.makeKeyAndOrderFront(nil)
    return child
  }
  override func performKeyEquivalent(with event: NSEvent) -> Bool {
    if remote && event.modifierFlags.contains(.command),
      let key = event.charactersIgnoringModifiers?.lowercased(),
      ["a", "c", "v", "x", "z", "f", "s", "r", "t", "l", "y"].contains(key)
    {
      if !event.isARepeat { keys.invokeMethod("shortcut", arguments: key) }
      return true
    }
    return super.performKeyEquivalent(with: event)
  }

  override func performClose(_ sender: Any?) {
    if self === Self.library && !Self.children.isEmpty {
      orderOut(nil)
      return
    }
    guard server != nil else {
      super.performClose(sender)
      return
    }
    keys.invokeMethod("close", arguments: nil)
  }

  override func close() {
    zoomCursor.restore()
    zoomArea = false
    guard server != nil else {
      super.close()
      return
    }
    Self.children = Self.children.filter { $0.value !== self }
    super.close()
    let engine = (contentViewController as? FlutterViewController)?.engine
    contentViewController = nil
    engine?.shutDownEngine()
    if Self.children.isEmpty && Self.library?.isVisible == false {
      Self.library?.makeKeyAndOrderFront(nil)
    }
  }
}

enum ScreenClipboard {
  static let formats = [
    ("gif", "com.compuserve.gif"), ("webp", "org.webmproject.webp"),
    ("mp4", "public.mpeg-4"), ("mov", "com.apple.quicktime-movie"),
    ("m4a", "public.mpeg-4-audio"), ("mp3", "public.mp3"),
    ("wav", "com.microsoft.waveform-audio"), ("png", "public.png"), ("jpg", "public.jpeg"),
  ]
  static let limit = 24 * 1024 * 1024
  static func handle(
    _ call: FlutterMethodCall, _ result: @escaping FlutterResult, _ board: NSPasteboard
  ) {
    let failure = FlutterError(
      code: "media", message: "Choose one supported image, video or audio file up to 24 MB.",
      details: nil)
    if call.method == "readMedia" {
      func send(_ bytes: Data) {
        if bytes.count > limit {
          result(failure)
          return
        }
        result(FlutterStandardTypedData(bytes: bytes))
      }
      if let files = board.readObjects(
        forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
        let url = files.first
      {
        guard files.count == 1,
          formats.contains(where: { $0.0 == url.pathExtension.lowercased() })
            || url.pathExtension.lowercased() == "jpeg",
          let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= limit,
          let data = try? Data(contentsOf: url, options: .mappedIfSafe)
        else {
          result(failure)
          return
        }
        send(data)
        return
      }
      let available = Set(board.types ?? [])
      for (_, type) in formats where available.contains(NSPasteboard.PasteboardType(type)) {
        if let data = board.data(forType: NSPasteboard.PasteboardType(type)) {
          send(data)
          return
        }
      }
      if let tiff = board.data(forType: .tiff), let bitmap = NSBitmapImageRep(data: tiff),
        let data = bitmap.representation(using: .png, properties: [:])
      {
        send(data)
        return
      }
      result(nil)
    } else if call.method == "writeMedia", let item = call.arguments as? [String: Any],
      let bytes = item["bytes"] as? FlutterStandardTypedData,
      let kind = item["kind"] as? String, bytes.data.count <= limit,
      let type = formats.first(where: { $0.0 == kind })?.1
    {
      let url = FileManager.default.temporaryDirectory.appendingPathComponent(
        "Hermes-\(UUID().uuidString).\(kind)")
      do { try bytes.data.write(to: url, options: .atomic) } catch {
        result(failure)
        return
      }
      let output = NSPasteboardItem()
      output.setString(url.absoluteString, forType: .fileURL)
      output.setData(bytes.data, forType: NSPasteboard.PasteboardType(type))
      board.clearContents()
      guard board.writeObjects([output]) else {
        try? FileManager.default.removeItem(at: url)
        result(failure)
        return
      }
      DispatchQueue.main.asyncAfter(deadline: .now() + 600) {
        try? FileManager.default.removeItem(at: url)
      }
      result(nil)
    } else {
      result(failure)
    }
  }
}

// NSCursor uses a process-wide hide count. Each viewer owns at most one
// hide, and must balance it even if Flutter tears down before mouse exit.
final class ZoomCursor {
  private var hidden = false
  private let hideCursor: () -> Void
  private let showCursor: () -> Void
  init(
    hide: @escaping () -> Void = { NSCursor.hide() },
    show: @escaping () -> Void = { NSCursor.unhide() }
  ) {
    hideCursor = hide
    showCursor = show
  }
  func update(overSurface: Bool, active: Bool) {
    if overSurface && active {
      if !hidden {
        hideCursor()
        hidden = true
      }
    } else {
      restore()
    }
  }
  func restore() {
    if hidden {
      showCursor()
      hidden = false
    }
  }
  deinit { restore() }
}
