import Carbon.HIToolbox
import Cocoa
import CryptoKit
import FlutterMacOS
import UserNotifications

class MainFlutterWindow: NSWindow, NSDraggingDestination {
  private var mode = "Connecting"
  private var statusItem: NSStatusItem?
  private var hotKey: EventHotKeyRef?
  private var favorites = [[String: String]]()
  private var frameKey: String {
    "Screen-" + SHA256.hash(data: Data(tabID.utf8)).map { String(format: "%02x", $0) }.joined()
  }

  private func syncFocus(key: Bool? = nil) {
    guard remote else { return }
    keys.invokeMethod(
      "focusState",
      arguments: [
        "key": (key ?? isKeyWindow) && NSApp.isActive, "visible": occlusionState.contains(.visible),
      ])
  }

  private static func handBackAll() {
    for child in children.values { child.keys.invokeMethod("handBackAll", arguments: nil) }
  }
  private static func saveTabs() {
    UserDefaults.standard.set(tabOrder, forKey: "LastScreens")
  }

  // Editing local text must not stop window focus and occlusion reports.
  private var editingLocalText = false
  private var remote = false
  private(set) var pendingConnect = false

  private func deliverConnect() {
    guard remote, pendingConnect else { return }
    pendingConnect = false
    keys.invokeMethod("connect", arguments: nil)
  }

  private let zoomCursor = ZoomCursor()
  private var zoomArea = false

  private func syncCursor() {
    zoomCursor.update(overSurface: zoomArea, active: remote && isKeyWindow)
  }

  override func resignKey() {
    zoomCursor.restore()
    super.resignKey()
    syncFocus(key: false)
  }

  override func becomeKey() {
    super.becomeKey()
    syncFocus(key: true)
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
  private var tabID = ""
  private var profileTitle = ""
  private var hostTitle = ""
  private var still: FlutterStandardTypedData?
  private var previewID: String?
  private static var libraryVisible: Bool {
    library?.occlusionState.contains(.visible) == true
  }
  // The library alone receives the card image. Sibling windows only receive
  // the small switcher thumbnail, irrespective of how many viewers are open.
  private func deviceFrame(_ frame: [String: Any]? = nil) {
    guard let id = previewID, Self.children[tabID] === self else { return }
    var payload: [String: Any] = ["id": id]
    if let frame = frame {
      guard Self.previews, let bytes = frame["bytes"] as? FlutterStandardTypedData,
        bytes.data.count <= 5 * 1024 * 1024, let taken = frame["taken"] as? NSNumber
      else { return }
      payload["bytes"] = bytes
      payload["taken"] = taken
    }
    Self.library?.windows.invokeMethod("deviceFrame", arguments: payload)
  }
  private var subscribed = false
  private var swapButtons = false
  private static var tabOrder = [String]()
  private static var previews = true
  private static var enabled: Bool {
    UserDefaults.standard.object(forKey: "HermesScreenSwitcher") as? Bool ?? true
  }

  static func focusScreen(_ id: String) {
    guard let window = children[id] else { return }
    window.deminiaturize(nil)
    window.makeKeyAndOrderFront(nil)
  }

  static func stripState() -> [String: Any] {
    let items = tabOrder.compactMap { id -> [String: Any]? in
      guard let window = children[id] else { return nil }
      var item: [String: Any] = [
        "id": id, "title": window.profileTitle, "host": window.hostTitle, "status": window.mode,
      ]
      if previews && enabled { item["bytes"] = window.still }
      return item
    }
    return ["enabled": enabled, "previews": previews, "items": items, "libraryVisible": libraryVisible]
  }

  private static func publishStrip() {
    let state = stripState()
    for window in children.values {
      if !previews || !enabled { window.still = nil }
      if window.subscribed { window.windows.invokeMethod("strip", arguments: state) }
    }
  }

  private func share(_ picture: FlutterStandardTypedData) {
    guard Self.enabled, Self.previews, picture.data.count <= 131072,
      Self.children[tabID] === self, still?.data != picture.data
    else { return }
    still = picture
    for window in Self.children.values where window.subscribed {
      window.windows.invokeMethod("still", arguments: ["id": tabID, "bytes": picture])
    }
  }

  private static var children = [String: MainFlutterWindow]()
  private static weak var library: MainFlutterWindow?

  override func awakeFromNib() {
    Self.library = self
    setup()
    super.awakeFromNib()
    setupMenu()
  }
  private func observeVisibility() {
    for name in [
      NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification,
    ] {
      NotificationCenter.default.addObserver(
        self, selector: #selector(activationChanged), name: name, object: NSApp)
    }
    NotificationCenter.default.addObserver(
      self, selector: #selector(visibilityChanged),
      name: NSWindow.didChangeOcclusionStateNotification, object: self)
  }

  @objc private func activationChanged() {
    syncFocus()
    if NSApp.isActive { syncCursor() } else { zoomCursor.restore() }
  }
  @objc private func visibilityChanged() {
    if self !== Self.library {
      syncFocus()
      return
    }
    windows.invokeMethod("visibility", arguments: Self.libraryVisible)
    for window in Self.children.values where window.previewID != nil && window.subscribed {
      window.windows.invokeMethod("libraryVisible", arguments: Self.libraryVisible)
    }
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
      case "editingLocalText": self?.editingLocalText = enabled
      case "zoomCursor": self?.zoomArea = enabled
      case "cursorShape":
        if let self, self.remote, self.isKeyWindow, NSApp.isActive {
          (RemotePointer.cursor(call.arguments) ?? NSCursor.arrow).set()
        }
      case "active":
        self?.remote = enabled
        self?.syncFocus()
        self?.deliverConnect()
      default:
        result(FlutterMethodNotImplemented)
        return
      }
      self?.syncCursor()
      result(nil)
    }
    observeVisibility()
    registerForDraggedTypes([.fileURL])
    let files = FlutterMethodChannel(name: "dev.hermesscreens/files", binaryMessenger: messenger)
    files.setMethodCallHandler { [weak self] call, result in
      guard let self else {
        result(nil)
        return
      }
      let board = NSPasteboard.general
      switch call.method {
      case "count": result(board.changeCount)
      case "replaceText":
        guard self.isKeyWindow, NSApp.isActive, let args = call.arguments as? [String: Any],
          args["count"] as? Int == board.changeCount, let text = args["text"] as? String
        else {
          result(nil)
          return
        }
        board.clearContents()
        board.setString(text, forType: .string)
        result(board.changeCount)
      case "pick", "pickKey", "pickFiles", "destination":
        let key = call.method == "pickKey"
        let picking = call.method == "pick" || call.method == "pickFiles"
        let picker = NSOpenPanel()
        picker.canChooseFiles = picking || key
        picker.canChooseDirectories = !key && call.method != "pickFiles"
        picker.allowsMultipleSelection = picking
        picker.canCreateDirectories = !picking
        picker.prompt = key ? "Import private key" : picking ? "Send" : "Receive here"
        picker.beginSheetModal(for: self) { answer in
          guard answer == .OK else {
            result(nil)
            return
          }
          if picking || key { result(picker.urls.map { $0.path }) } else { result(picker.url?.path) }
        }
      case "reveal":
        if let path = call.arguments as? String {
          NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
        }
        result(nil)
      default: result(FlutterMethodNotImplemented)
      }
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
      case "cpu": result(Processor.counters())
      case "handBackAll":
        Self.handBackAll()
        result(nil)
      case "restore": result(UserDefaults.standard.stringArray(forKey: "LastScreens") ?? [])
      case "deviceFrame":
        if let frame = call.arguments as? [String: Any] { self.deviceFrame(frame) }
        result(nil)
      case "status":
        if let value = call.arguments as? String, value != self.mode {
          self.mode = value
          if value == "Connecting" || value == "Offline" { self.deviceFrame() }
          Self.publishStrip()
        }
        result(nil)
      case "favorites":
        self.favorites = call.arguments as? [[String: String]] ?? []
        result(nil)
      case "allowAlerts":
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) {
          ok, _ in
          DispatchQueue.main.async { result(ok) }
        }
      case "alert":
        if let body = call.arguments as? String {
          let content = UNMutableNotificationContent()
          content.title = "Agent needs your attention"
          content.body = body
          content.sound = .default
          UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
        }
        result(nil)
      case "swapButtons":
        if self === Self.library, let data = call.arguments as? [String: Any],
          let id = data["id"] as? String, let value = data["value"] as? Bool,
          let viewer = Self.children[id]
        {
          viewer.swapButtons = value
          if viewer.subscribed { viewer.windows.invokeMethod("swapButtons", arguments: value) }
        } else if Self.children[self.tabID] === self, let value = call.arguments as? Bool {
          self.swapButtons = value
          Self.library?.windows.invokeMethod(
            "swapButtons", arguments: ["id": self.tabID, "value": value])
        }
        result(nil)
      case "subscribe":
        self.subscribed = true
        self.windows.invokeMethod("swapButtons", arguments: self.swapButtons)
        self.windows.invokeMethod("strip", arguments: Self.stripState())
        result(nil)
      case "still":
        if let bytes = call.arguments as? FlutterStandardTypedData { self.share(bytes) }
        result(nil)
      case "focus":
        if let id = call.arguments as? String { Self.focusScreen(id) }
        result(nil)
      case "library":
        Self.library?.deminiaturize(nil)
        Self.library?.makeKeyAndOrderFront(nil)
        result(nil)
      case "switcher":
        if let value = call.arguments as? Bool {
          UserDefaults.standard.set(value, forKey: "HermesScreenSwitcher")
          Self.publishStrip()
        }
        result(nil)
      case "previews":
        if let value = call.arguments as? Bool {
          Self.previews = value
          Self.publishStrip()
        }
        result(nil)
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
      if config["watch"] as? Bool == false {
        // A restored window may still be starting its Flutter engine.
        existing.pendingConnect = true
        existing.deliverConnect()
      }
      focusScreen(id)
      return existing
    }
    let child = MainFlutterWindow(
      contentRect: NSRect(x: 0, y: 0, width: 1060, height: 760),
      styleMask: [.titled, .resizable, .closable, .miniaturizable], backing: .buffered,
      defer: false)
    child.initial = config
    child.initial?["id"] = id
    child.tabID = id
    child.swapButtons = config["swapButtons"] as? Bool ?? false
    child.previewID = config["previewID"] as? String
    child.profileTitle = config["display"] as? String ?? ""
    child.hostTitle = config["label"] as? String ?? ""
    previews = config["previews"] as? Bool ?? true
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
    _ = child.setFrameUsingName(child.frameKey)
    _ = child.setFrameAutosaveName(child.frameKey)
    Self.children[id] = child
    tabOrder.append(id)
    saveTabs()
    publishStrip()
    child.makeKeyAndOrderFront(nil)
    return child
  }
  override func performKeyEquivalent(with event: NSEvent) -> Bool {
    if event.modifierFlags.intersection([.command, .shift, .option, .control]) == .command,
      let index = Int(event.charactersIgnoringModifiers ?? ""), index > 0,
      index <= Self.tabOrder.count
    {
      Self.focusScreen(Self.tabOrder[index - 1])
      return true
    }
    if remote && !editingLocalText && event.modifierFlags.contains(.command),
      let key = event.charactersIgnoringModifiers?.lowercased(),
      ["a", "c", "v", "x", "z", "f", "s", "r", "t", "l", "y"].contains(key)
    {
      if !event.isARepeat {
        keys.invokeMethod("shortcut", arguments: [
          "key": key, "shift": event.modifierFlags.contains(.shift),
          "alt": event.modifierFlags.contains(.option),
          "ctrl": event.modifierFlags.contains(.control),
        ])
      }
      return true
    }
    return super.performKeyEquivalent(with: event)
  }

  func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
    remote && sender.draggingPasteboard.availableType(from: [.fileURL]) != nil ? .copy : []
  }
  func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
    guard remote,
      let urls = sender.draggingPasteboard.readObjects(
        forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty
    else { return false }
    NSApp.activate(ignoringOtherApps: true)
    makeKeyAndOrderFront(nil)
    DispatchQueue.main.async { self.keys.invokeMethod("drop", arguments: urls.map { $0.path }) }
    return true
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
    saveFrame(usingName: frameKey)
    deviceFrame()
    Self.children.removeValue(forKey: tabID)
    Self.tabOrder.removeAll { $0 == tabID }
    Self.saveTabs()
    Self.publishStrip()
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

// Use a native pointer at fit so mouse motion never waits for a new frame.
// Only the cursor shape and hotspot cross the Flutter channel.
enum RemotePointer {
  static func cursor(_ value: Any?) -> NSCursor? {
    guard let args = value as? [String: Any],
      let w = args["width"] as? Int, let h = args["height"] as? Int,
      let x = args["x"] as? Int, let y = args["y"] as? Int,
      let data = (args["rgba"] as? FlutterStandardTypedData)?.data,
      (0...1024).contains(w), (0...1024).contains(h), data.count == w * h * 4
    else { return nil }
    if w == 0 || h == 0 {
      let blank = NSImage(size: NSSize(width: 1, height: 1), flipped: false) { _ in true }
      return NSCursor(image: blank, hotSpot: .zero)
    }
    guard (0..<w).contains(x), (0..<h).contains(y),
      let provider = CGDataProvider(data: data as CFData),
      let image = CGImage(
        width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
          .union(.byteOrder32Big),
        provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    else { return nil }
    let scale = min(1, 128 / CGFloat(max(w, h)))
    let size = NSSize(width: CGFloat(w) * scale, height: CGFloat(h) * scale)
    let spot = NSPoint(x: CGFloat(x) * scale, y: CGFloat(y) * scale)
    return NSCursor(image: NSImage(cgImage: image, size: size), hotSpot: spot)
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

extension MainFlutterWindow: NSMenuDelegate {
  private func setupMenu() {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    statusItem = item
    if #available(macOS 11.0, *) {
      item.button?.image = NSImage(
        systemSymbolName: "rectangle.on.rectangle", accessibilityDescription: "Hermes Screens")
    } else {
      item.button?.title = "HS"
    }
    item.menu = NSMenu()
    item.menu?.delegate = self
    var spec = EventTypeSpec(
      eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
    InstallEventHandler(
      GetApplicationEventTarget(),
      { _, event, _ in
        var id = EventHotKeyID()
        guard let event,
          GetEventParameter(
            event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
            MemoryLayout<EventHotKeyID>.size, nil, &id) == noErr, id.signature == 0x4845_524d
        else { return OSStatus(eventNotHandledErr) }
        DispatchQueue.main.async { MainFlutterWindow.library?.showLibrary() }
        return noErr
      }, 1, &spec, nil, nil)
    RegisterEventHotKey(
      UInt32(kVK_ANSI_H), UInt32(controlKey | optionKey),
      EventHotKeyID(signature: 0x4845_524d, id: 1), GetApplicationEventTarget(), 0, &hotKey)
  }
  @objc private func showLibrary() {
    NSApp.activate(ignoringOtherApps: true)
    deminiaturize(nil)
    makeKeyAndOrderFront(nil)
    windows.invokeMethod("search", arguments: nil)
  }
  @objc private func choose(_ sender: NSMenuItem) {
    guard let id = sender.representedObject as? String else { return }
    NSApp.activate(ignoringOtherApps: true)
    if Self.children[id] != nil {
      Self.focusScreen(id)
    } else {
      showLibrary()
      windows.invokeMethod("favorite", arguments: id)
    }
  }
  @objc private func releaseScreens() { Self.handBackAll() }
  func menuNeedsUpdate(_ menu: NSMenu) {
    menu.removeAllItems()
    func add(_ title: String, _ action: Selector, _ id: String? = nil) -> NSMenuItem {
      let row = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
      row.target = self
      row.representedObject = id
      return row
    }
    _ = add(hotKey == nil ? "Find a screen" : "Find a screen     ⌃⌥H", #selector(showLibrary))
    if !Self.tabOrder.isEmpty {
      menu.addItem(.separator())
      for (i, id) in Self.tabOrder.enumerated() {
        guard let w = Self.children[id] else { continue }
        let row = add(
          w.profileTitle + " · " + w.hostTitle + " · " + w.mode, #selector(choose(_:)), id)
        if i < 9 { row.keyEquivalent = String(i + 1) }
        if Self.enabled, Self.previews, let data = w.still?.data, let img = NSImage(data: data) {
          img.size = NSSize(width: 52, height: 32)
          row.image = img
        }
      }
      _ = add("Hand back all screens", #selector(releaseScreens))
    }
    let more = favorites.filter { Self.children[$0["id"] ?? ""] == nil }
    if !more.isEmpty {
      menu.addItem(.separator())
      for f in more {
        _ = add(
          "★ " + (f["title"] ?? "") + " · " + (f["host"] ?? ""), #selector(choose(_:)), f["id"])
      }
    }
    menu.addItem(.separator())
    menu.addItem(
      withTitle: "Quit Hermes Screens", action: #selector(NSApplication.terminate(_:)),
      keyEquivalent: "q")
  }
}
