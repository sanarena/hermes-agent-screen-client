import Carbon.HIToolbox
import Cocoa
import Quartz
import CryptoKit
import ServiceManagement
import SystemConfiguration
import Network
import FlutterMacOS
import flutter_webrtc
import WebRTC
import UserNotifications

class MainFlutterWindow: NSWindow, NSDraggingDestination, NSDraggingSource, NSFilePromiseProviderDelegate {
  // Ordinary local app changes belong to one window. Only revisions
  // explicitly shared by an open viewer can follow a window switch.
  private static weak var clipboardSource: MainFlutterWindow?
  private func shareRevision(_ revision: Int?) {
    if let revision {
      guard Self.children[tabID] === self, revision == NSPasteboard.general.changeCount else { return }
      Self.clipboardSource = self
    } else {
      guard Self.clipboardSource === self else { return }
      Self.clipboardSource = nil
    }
    for window in Self.children.values where window !== self {
      window.keys.invokeMethod("clipboardRevision", arguments: revision)
    }
  }
  private static weak var clipboardOwner: MainFlutterWindow?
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
    if Self.clipboardOwner !== self { Self.clipboardOwner = nil }
    super.becomeKey()
    syncFocus(key: true)
    if let view = contentView,
      !view.bounds.contains(view.convert(mouseLocationOutsideOfEventStream, from: nil))
    {
      zoomArea = false
    }
    syncCursor()
  }

  // Every Mac viewer has a separate Flutter engine. Relay requests only to
  // live SFTP windows. No server credentials or local paths go on the drag board.
  private var sessions: FlutterMethodChannel!
  private var fileFocus: String?
  private var participants = Set<String>()
  private static var jobLists = [String: [String: Any]]()
  private static var clipboardOffer: [String: Any]?

  private static func participant(_ owner: String) -> MainFlutterWindow? {
    if let main = library, main.participants.contains(owner) { return main }
    return children.values.first { $0.participants.contains(owner) }
  }

  private func broadcast(_ data: [String: Any]) {
    guard let owner = data["owner"] as? String else { return }
    if data["jobs"] != nil { Self.jobLists[owner] = data }
    if let offer = data["offer"] { Self.clipboardOffer = offer as? [String: Any] }
    if data["closed"] as? Bool == true {
      Self.jobLists.removeValue(forKey: owner)
      if fileFocus == owner { fileFocus = nil }
      participants.remove(owner)
      if Self.clipboardOffer?["owner"] as? String == owner { Self.clipboardOffer = nil }
    }
    for window in Array(Self.children.values) + [Self.library].compactMap({ $0 })
    where window !== self && !window.participants.isEmpty {
      window.sessions.invokeMethod("notice", arguments: data)
    }
  }

  private func sessionCall(_ call: FlutterMethodCall, _ result: @escaping FlutterResult) {
    guard let data = call.arguments as? [String: Any], let owner = data["owner"] as? String else {
      result(nil); return
    }
    switch call.method {
    case "focus":
      if data["focused"] as? Bool == true { fileFocus = owner }
      else if fileFocus == owner { fileFocus = nil }
    case "join":
      participants.insert(owner)
      for notice in Self.jobLists.values { sessions.invokeMethod("notice", arguments: notice) }
      if let offer = Self.clipboardOffer {
        sessions.invokeMethod("notice", arguments: ["owner": owner, "offer": offer])
      }
    case "notice", "leave":
      if participants.contains(owner) { broadcast(data) }
    case "request":
      if !participants.isEmpty, let target = Self.participant(owner) {
        target.sessions.invokeMethod("request", arguments: data, result: result)
        return
      }
    default: break
    }
    result(nil)
  }

  private func editText(_ path: String, _ result: @escaping FlutterResult) {
    let pick = NSOpenPanel()
    pick.directoryURL = URL(fileURLWithPath: "/Applications")
    pick.title = "Choose a text editor"
    pick.message = "Saving changes in this editor updates the remote file while ScreenRobin watches it."
    pick.prompt = "Open in editor"
    pick.allowedFileTypes = ["app"]
    pick.beginSheetModal(for: self) { response in
      guard response == .OK, let app = pick.url else { result(false); return }
      NSWorkspace.shared.open([URL(fileURLWithPath: path)], withApplicationAt: app,
        configuration: NSWorkspace.OpenConfiguration()) { _, error in
          DispatchQueue.main.async { result(error == nil) }
        }
    }
  }

  private func quickLook(_ path: String, _ result: @escaping FlutterResult) {
    let sheet = NSPanel(contentRect: NSRect(x: 0, y: 0, width: min(840, frame.width),
      height: min(620, frame.height)), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
    sheet.title = "Quick Look"
    guard let preview = QLPreviewView(frame: sheet.contentView!.bounds, style: .normal) else {
      result(FlutterError(code: "preview", message: "Preview unavailable", details: nil)); return
    }
    let close = NSButton(title: "Done", target: self, action: #selector(closePreview))
    close.keyEquivalent = "\r"
    close.frame = NSRect(x: sheet.frame.width - 92, y: 6, width: 82, height: 30)
    close.autoresizingMask = [.minXMargin,.maxYMargin]
    preview.frame.origin.y = 42
    preview.frame.size.height -= 42
    preview.autoresizingMask = [.width,.height]
    sheet.contentView?.addSubview(close)
    sheet.contentView?.addSubview(preview)
    preview.previewItem = URL(fileURLWithPath: path) as NSURL
    beginSheet(sheet) { _ in
      preview.close()
      result(nil)
    }
  }
  @objc private func closePreview() {
    if let panel = attachedSheet { endSheet(panel) }
  }

  private var sftpDrops: FlutterMethodChannel!
  private var acceptsSftp = false
  private var latestDrag: NSEvent?

  private struct Export {
    let id: Int
    let owner: String
    let items: [[String: Any]]
  }
  private var pendingExport: Export?
  private var exporting: Export?

  override func sendEvent(_ event: NSEvent) {
    if acceptsSftp || remote {
      if event.type == .leftMouseDown || event.type == .leftMouseUp {
        latestDrag = nil
        discardPendingExport()
      } else if event.type == .leftMouseDragged {
        latestDrag = event
      }
    }
    super.sendEvent(event)
    if event.type == .leftMouseDragged { exportIfOutside() }
  }

  private func discardPendingExport() {
    if let batch = pendingExport {
      sftpDrops.invokeMethod("cancelPromise", arguments: batch.id)
      pendingExport = nil
    }
  }

  private func promise(_ value: Any?) -> Bool {
    guard acceptsSftp, latestDrag != nil, let args = value as? [String: Any],
      let id = args["id"] as? Int, let owner = args["owner"] as? String, let items = args["items"] as? [[String: Any]],
      !items.isEmpty, items.allSatisfy({ item in
        guard let name = item["name"] as? String, item["directory"] is Bool else { return false }
        return !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.contains(":")
      })
    else { return false }
    pendingExport = Export(id: id, owner: owner, items: items)
    // The first drag event may already have crossed the window edge.
    exportIfOutside()
    return true
  }

  private func exportIfOutside() {
    guard let batch = pendingExport, let event = latestDrag, let view = contentView else { return }
    let pos = view.convert(event.locationInWindow, from: nil)
    guard !view.bounds.contains(pos) else { return }
    pendingExport = nil
    latestDrag = nil
    exporting = batch
    // AppKit takes over tracking, so Flutter won't get the real mouse-up.
    // End the internal drag outside all Flutter targets before handing it off.
    if let up = NSEvent.mouseEvent(with: .leftMouseUp, location: event.locationInWindow,
      modifierFlags: event.modifierFlags, timestamp: event.timestamp, windowNumber: windowNumber,
      context: nil, eventNumber: event.eventNumber, clickCount: 1, pressure: 0) {
      super.sendEvent(up)
    }
    let items = batch.items.enumerated().map { index, info -> NSDraggingItem in
      let folder = info["directory"] as? Bool == true
      let provider = NSFilePromiseProvider(fileType: folder ? "public.folder" : "public.data", delegate: self)
      provider.userInfo = ["name": info["name"]!, "id": batch.id, "index": index, "folder": folder]
      let item = NSDraggingItem(pasteboardWriter: provider)
      let icon = NSImage(named: folder ? NSImage.folderName : NSImage.multipleDocumentsName)
      let offset = CGFloat(min(index, 3)) * 4
      item.setDraggingFrame(NSRect(x: pos.x - 18 + offset, y: pos.y - 18 + offset,
                                   width: 36, height: 36), contents: icon)
      return item
    }
    let session = view.beginDraggingSession(with: items, event: event, source: self)
    session.draggingFormation = .pile
  }

  func draggingSession(_ session: NSDraggingSession, endedAt point: NSPoint,
                       operation: NSDragOperation) {
    if let id = exporting?.id, operation.isEmpty {
      sftpDrops.invokeMethod("cancelPromise", arguments: id)
    }
    exporting = nil
  }

  func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
    .copy
  }

  func filePromiseProvider(_ provider: NSFilePromiseProvider, fileNameForType type: String) -> String {
    (provider.userInfo as? [String: Any])?["name"] as? String ?? "Download"
  }

  func filePromiseProvider(_ provider: NSFilePromiseProvider, writePromiseTo url: URL,
                           completionHandler: @escaping (Error?) -> Void) {
    // AppKit supplies the destination only after a drop, including any
    // conflict-free filename Finder has chosen. Never download on hover.
    guard let info = provider.userInfo as? [String: Any], let id = info["id"] as? Int,
      let index = info["index"] as? Int, url.isFileURL else {
      completionHandler(CocoaError(.fileWriteUnknown)); return
    }
    // Finder grants sandbox access to the promised URL, not its siblings.
    // Stage directories privately so recursive downloads can use a temporary
    // sibling and commit without replacing an existing Finder item.
    let files = FileManager.default
    let stage: URL?
    let output: URL
    if info["folder"] as? Bool == true {
      let temp = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
      do {
        try files.createDirectory(at: temp, withIntermediateDirectories: false)
      } catch {
        completionHandler(error)
        return
      }
      stage = temp
      output = temp.appendingPathComponent(url.lastPathComponent, isDirectory: false)
    } else {
      stage = nil
      output = url
    }
    sftpDrops.invokeMethod("writePromise", arguments: ["id": id, "index": index, "path": output.path]) { value in
      defer { if let stage { try? files.removeItem(at: stage) } }
      guard value as? Bool == true else {
        completionHandler(CocoaError(.fileWriteUnknown))
        return
      }
      do {
        if stage != nil { try files.moveItem(at: output, to: url) }
        completionHandler(nil)
      } catch {
        self.sftpDrops.invokeMethod("exportFailed", arguments: id)
        completionHandler(error)
      }
    }
  }

  private var keys: FlutterMethodChannel!
  private var windows: FlutterMethodChannel!
  private var initial: [String: Any]?
  private var server: String?
  static func isUsing(_ serverKey: String) -> Bool {
    children.values.contains { $0.server == serverKey }
  }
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
  private var screenHost: MacScreenHost?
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
    library?.windows.invokeMethod("openScreens", arguments: tabOrder)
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

  static func reopenLibrary() {
    library?.deminiaturize(nil)
    library?.makeKeyAndOrderFront(nil)
  }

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
    if self === Self.library {
      screenHost = MacScreenHost(messenger)
      screenHost?.onStatus = { [weak self] status in
        let button = self?.statusItem?.button
        button?.toolTip = status ?? "ScreenRobin"
        button?.contentTintColor = status == nil ? nil : .systemOrange
      }
    }
    keys = FlutterMethodChannel(name: "dev.hermesscreens/keys", binaryMessenger: messenger)
    keys.setMethodCallHandler { [weak self] call, result in
      let enabled = call.arguments as? Bool ?? false
      switch call.method {
      case "clipboardRevision": self?.shareRevision(call.arguments as? Int)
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
    sessions = FlutterMethodChannel(name: "dev.hermesscreens/sftp-sessions", binaryMessenger: messenger)
    sessions.setMethodCallHandler { [weak self] call, result in
      guard let self else { result(nil); return }
      self.sessionCall(call, result)
    }
    sftpDrops = FlutterMethodChannel(name: "dev.hermesscreens/sftp-drag", binaryMessenger: messenger)
    sftpDrops.setMethodCallHandler { [weak self] call, result in
      guard let self else { result(false); return }
      switch call.method {
      case "enabled":
        self.acceptsSftp = call.arguments as? Bool ?? false
        self.latestDrag = nil
        self.discardPendingExport()
        result(nil)
      case "export":
        guard let paths = call.arguments as? [String], !paths.isEmpty, let view = self.contentView,
              let event = self.latestDrag, NSEvent.pressedMouseButtons & 1 != 0
        else { result(false); return }
        let point = view.convert(event.locationInWindow, from: nil)
        let items = paths.enumerated().map { index, path -> NSDraggingItem in
          let item = NSDraggingItem(pasteboardWriter: NSURL(fileURLWithPath: path))
          let offset = CGFloat(min(index, 5) * 3)
          item.setDraggingFrame(NSRect(x: point.x - 16 + offset, y: point.y - 16 + offset,
              width: 32, height: 32), contents: NSWorkspace.shared.icon(forFile: path))
          return item
        }
        self.latestDrag = nil
        _ = view.beginDraggingSession(with: items, event: event, source: self)
        result(true)
      case "promise": result(self.promise(call.arguments))
      default: result(FlutterMethodNotImplemented)
      }
    }
    registerForDraggedTypes([.fileURL] + NSFilePromiseReceiver.readableDraggedTypes.map { NSPasteboard.PasteboardType($0) })
    let files = FlutterMethodChannel(name: "dev.hermesscreens/files", binaryMessenger: messenger)
    files.setMethodCallHandler { [weak self] call, result in
      guard let self else {
        result(nil)
        return
      }
      let board = NSPasteboard.general
      switch call.method {
      case "readFiles", "writeFiles":
        ScreenClipboard.handle(call, result, board)
      case "count": result(board.changeCount)
      case "claimClipboard":
        guard self.isKeyWindow, NSApp.isActive else { result(nil); return }
        result(Self.clipboardOwner === self)
        Self.clipboardOwner = self
      case "syncAllowed":
        let excluded = Set(["org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType",
          "org.nspasteboard.AutoGeneratedType", "public.file-url", "NSFilenamesPboardType"])
        result(!(board.types ?? []).contains { excluded.contains($0.rawValue) })
      case "replaceText":
        guard let args = call.arguments as? [String: Any],
          args["viewer"] as? Bool == false || (self.isKeyWindow && NSApp.isActive),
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
        // The host can be running in the menu bar with its library hidden.
        if !self.isVisible { self.makeKeyAndOrderFront(nil) }
        NSApp.activate(ignoringOtherApps: true)
        picker.beginSheetModal(for: self) { answer in
          guard answer == .OK else {
            result(nil)
            return
          }
          if picking || key { result(picker.urls.map { $0.path }) } else { result(picker.url?.path) }
        }
      case "quickLook", "editText":
        guard let path = call.arguments as? String else { result(false); return }
        if call.method == "quickLook" { self.quickLook(path, result) } else { self.editText(path, result) }
        return
      case "reveal":
        if let path = call.arguments as? String {
          NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
        }
        result(nil)
      default: result(FlutterMethodNotImplemented)
      }
    }
    let media = FlutterMethodChannel(name: "dev.hermesscreens/media", binaryMessenger: messenger)
    media.setMethodCallHandler { [weak self] call, result in
      if call.method == "writeInline", let args = call.arguments as? [String: Any],
        args["viewer"] as? Bool != false, self?.isKeyWindow != true || !NSApp.isActive
      { result(nil); return }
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
          if value == "Connecting" || value == "Offline" || value == "Disconnected" { self.deviceFrame() }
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
        result((call.arguments as? String).map(Self.isUsing) ?? false)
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
    child.hostTitle = config["switcherHost"] as? String ?? config["label"] as? String ?? ""
    previews = config["previews"] as? Bool ?? true
    child.server = config["serverKey"] as? String ?? id
    child.isReleasedWhenClosed = false
    child.isRestorable = false
    child.title = config["title"] as? String ?? "ScreenRobin"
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
    if acceptsSftp, event.modifierFlags.intersection([.command,.shift,.option,.control]) == .command,
       event.charactersIgnoringModifiers?.lowercased() == "s" {
      if !event.isARepeat { sessions.invokeMethod("save", arguments: [:]) }
      return true
    }
    // The Edit menu otherwise consumes Cmd+C/V before Flutter can dispatch
    // them to a non-text file list. Leave normal text responders untouched.
    if acceptsSftp, let owner = fileFocus, event.modifierFlags.contains(.command),
       event.modifierFlags.intersection([.option,.control]).isEmpty,
       let key = event.charactersIgnoringModifiers?.lowercased(),
       ["a","c","v","x","d","i","z","f","r","g","n","1","2"].contains(key) {
      if !event.isARepeat {
        sessions.invokeMethod("key", arguments: ["owner":owner,"key":key,
          "shift":event.modifierFlags.contains(.shift)])
      }
      return true
    }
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
    if let source = sender.draggingSource as? MainFlutterWindow {
      if source === self { return [] }
      if source.exporting != nil { return acceptsSftp ? .copy : [] }
    }
    return (remote || acceptsSftp) && sender.draggingPasteboard.availableType(from: [.fileURL]) != nil ? .copy : []
  }
  func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
    if let source = sender.draggingSource as? MainFlutterWindow, source !== self,
       acceptsSftp, let batch = source.exporting {
      makeKeyAndOrderFront(nil)
      source.sessions.invokeMethod("request", arguments: ["drag": batch.id, "owner": batch.owner]) {
        [weak self] value in
        if let offer = value as? [String: Any] { self?.sessions.invokeMethod("drag", arguments: offer) }
      }
      return true
    }
    guard remote || acceptsSftp,
      let urls = sender.draggingPasteboard.readObjects(
        forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty
    else { return false }
    NSApp.activate(ignoringOtherApps: true)
    makeKeyAndOrderFront(nil)
    let target = acceptsSftp ? sftpDrops : keys
    DispatchQueue.main.async { target?.invokeMethod("drop", arguments: urls.map { $0.path }) }
    return true
  }
  override func performClose(_ sender: Any?) {
    if self === Self.library && (!Self.children.isEmpty || screenHost?.status != nil) {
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
    if self === Self.library && screenHost?.status != nil {
      orderOut(nil)
      return
    }
    zoomCursor.restore()
    zoomArea = false
    guard server != nil else {
      super.close()
      return
    }
    for id in Array(participants) { broadcast(["owner": id, "closed": true, "jobs": []]) }
    saveFrame(usingName: frameKey)
    deviceFrame()
    shareRevision(nil)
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
    if call.method == "readFiles" {
      guard board.types?.contains(.fileURL) == true,
        let urls = board.readObjects(forClasses: [NSURL.self],
          options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty,
        urls.count <= 1024, urls.allSatisfy({ $0.isFileURL && ($0.host ?? "").isEmpty })
      else { result(nil); return }
      // A manual media copy includes a temporary URL for Finder. Retain
      // its inline representation when pasting in a remote editor.
      if urls.count == 1, let url = urls.first, url.lastPathComponent.hasPrefix("ScreenRobin-"),
        url.deletingLastPathComponent().standardizedFileURL == FileManager.default.temporaryDirectory.standardizedFileURL,
        formats.contains(where: { board.types?.contains(NSPasteboard.PasteboardType($0.1)) == true }) {
        result(nil)
      } else {
        result(urls.map { $0.path })
      }
      return
    }
    if call.method == "writeFiles" {
      guard let args = call.arguments as? [String: Any],
        let paths = args["paths"] as? [String], !paths.isEmpty,
        (args["revision"] as? Int).map({ $0 == board.changeCount }) ?? true
      else { result(false); return }
      board.clearContents()
      result(board.writeObjects(paths.map { NSURL(fileURLWithPath: $0) }))
      return
    }
    if call.method == "readMedia" || call.method == "readInline" {
      func send(_ bytes: Data) {
        if bytes.count > limit {
          result(failure)
          return
        }
        result(FlutterStandardTypedData(bytes: bytes))
      }
      if call.method == "readMedia", let files = board.readObjects(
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
    } else if (call.method == "writeMedia" || call.method == "writeInline"), let item = call.arguments as? [String: Any],
      let bytes = item["bytes"] as? FlutterStandardTypedData,
      let kind = item["kind"] as? String, bytes.data.count <= limit,
      let type = formats.first(where: { $0.0 == kind })?.1
    {
      if call.method == "writeInline" {
        guard item["count"] as? Int == board.changeCount
        else { result(nil); return }
        board.clearContents()
        guard board.setData(bytes.data, forType: NSPasteboard.PasteboardType(type))
        else { result(failure); return }
        result(board.changeCount)
        return
      }
      let url = FileManager.default.temporaryDirectory.appendingPathComponent(
        "ScreenRobin-\(UUID().uuidString).\(kind)")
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
        systemSymbolName: "rectangle.on.rectangle", accessibilityDescription: "ScreenRobin")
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
  @objc private func stopHosting() { screenHost?.stop() }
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
    if let status = screenHost?.status {
      menu.addItem(.separator())
      _ = add(status, #selector(showLibrary))
      _ = add("Stop hosting", #selector(stopHosting))
    }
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
      withTitle: "Quit ScreenRobin", action: #selector(NSApplication.terminate(_:)),
      keyEquivalent: "q")
  }
}
// Only the library engine can host. Release all held inputs on session loss.
final class MacScreenHost {
  private let channel: FlutterMethodChannel
  var onStatus: ((String?) -> Void)?
  private(set) var status: String? { didSet { onStatus?(status) } }
  private weak var videoPlugin: FlutterWebRTCPlugin?
  private let paths = NWPathMonitor()
  private var pendingNetwork: DispatchWorkItem?
  private var capture: MacScreenCapture?
  private var armed = false
  private var held = Set<Int>()
  private var buttons = 0
  private var last = CGPoint.zero
  private var previousClick: (Int, CGPoint, TimeInterval, Int)?
  private var observers = [NSObjectProtocol]()

  init(_ messenger: FlutterBinaryMessenger) {
    videoPlugin = FlutterWebRTCPlugin.instance(for: messenger)
    channel = FlutterMethodChannel(name: "dev.hermesscreens/host", binaryMessenger: messenger)
    channel.setMethodCallHandler { [weak self] call, result in self?.handle(call, result) }
    paths.pathUpdateHandler = { [weak self] _ in
      guard let self, self.status != nil else { return }
      self.pendingNetwork?.cancel()
      let update = DispatchWorkItem { [weak self] in
        self?.channel.invokeMethod("networkChanged", arguments: nil)
      }
      self.pendingNetwork = update
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: update)
    }
    paths.start(queue: .main)
    let workspace = NSWorkspace.shared.notificationCenter
    for (pause, resume) in [
      (NSWorkspace.sessionDidResignActiveNotification, NSWorkspace.sessionDidBecomeActiveNotification),
      (NSWorkspace.willSleepNotification, NSWorkspace.didWakeNotification),
      (NSWorkspace.screensDidSleepNotification, NSWorkspace.screensDidWakeNotification),
    ] {
      observers.append(workspace.addObserver(forName: pause, object: nil, queue: .main) {
        [weak self] _ in self?.suspend(pause)
      })
      observers.append(workspace.addObserver(forName: resume, object: nil, queue: .main) {
        [weak self] _ in self?.resume(pause)
      })
    }
    NotificationCenter.default.addObserver(
      self, selector: #selector(shutDown), name: NSApplication.willTerminateNotification, object: nil)
    DistributedNotificationCenter.default().addObserver(
      self, selector: #selector(lock), name: Self.locked, object: nil)
    DistributedNotificationCenter.default().addObserver(
      self, selector: #selector(unlock), name: NSNotification.Name("com.apple.screenIsUnlocked"),
      object: nil)
  }

  private static let locked = Notification.Name("com.apple.screenIsLocked")
  private var pauses = Set<Notification.Name>()
  @objc private func lock() { suspend(Self.locked) }
  @objc private func unlock() { resume(Self.locked) }

  private var available: Bool {
    guard pauses.isEmpty, let session = CGSessionCopyCurrentDictionary() as? [String: Any]
    else { return false }
    return session[kCGSessionOnConsoleKey as String] as? Bool == true
      && session["CGSSessionScreenIsLocked"] as? Bool != true
  }

  private func suspend(_ reason: Notification.Name) {
    guard pauses.insert(reason).inserted else { return }
    shutDown()
    channel.invokeMethod("pauseHosting", arguments: nil)
  }

  private func resume(_ reason: Notification.Name) {
    pauses.remove(reason)
    if pauses.isEmpty { channel.invokeMethod("resumeHosting", arguments: nil) }
  }

  deinit {
    paths.cancel()
    pendingNetwork?.cancel()
    for observer in observers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
    DistributedNotificationCenter.default().removeObserver(self)
    NotificationCenter.default.removeObserver(self)
  }
  func stop() {
    shutDown()
    channel.invokeMethod("stop", arguments: nil)
  }

  @objc private func shutDown() {
    capture?.stop()
    capture = nil
    status = nil
    releaseInput()
    armed = false
  }

  private func loginItem(_ enabled: Bool?, _ result: @escaping FlutterResult) {
    guard #available(macOS 13.0, *) else { result("unsupported"); return }
    let item = SMAppService.mainApp
    do {
      if enabled == true && (item.status == .notRegistered || item.status == .notFound) {
        try item.register()
      }
      if enabled == false && item.status != .notRegistered { try item.unregister() }
      switch item.status {
      case .enabled: result("enabled")
      case .requiresApproval: result("approval")
      case .notRegistered: result("disabled")
      case .notFound: result(enabled == true ? "unavailable" : "disabled")
      default: result("unavailable")
      }
    } catch {
      result(FlutterError(code: "login", message: error.localizedDescription, details: nil))
    }
  }

  private let error = FlutterError(
    code: "access", message: "Remote control is unavailable.", details: nil)
  private func handle(_ call: FlutterMethodCall, _ result: @escaping FlutterResult) {
    switch call.method {
    case "localHostname":
      result(SCDynamicStoreCopyLocalHostName(nil) as String?)
      return
    case "loginItem":
      loginItem(call.arguments as? Bool, result)
      return
    case "loginSettings":
      if #available(macOS 13.0, *) { SMAppService.openSystemSettingsLoginItems() }
    case "hostingAvailable":
      result(available)
      return
    case "status":
      status = available ? call.arguments as? String : nil
    case "startPointerCapture":
      guard #available(macOS 13.0, *), available, status != nil,
        let id = call.arguments as? String,
        let next = MacPointerCapture(id: id, channel: channel, plugin: videoPlugin)
      else { result(false); return }
      capture?.stop()
      capture = next
      Task { @MainActor in
        let started = (try? await next.start()) == true
        if !started { next.stop() }
        if started {
          result(true)
        } else {
          result(FlutterError(code: "capture", message: "Screen capture unavailable.", details: nil))
        }
      }
      return
    case "idleCapture":
      guard let args = call.arguments as? [Any], args.count == 2,
        args[0] as? String == capture?.id, let idle = args[1] as? Bool,
        available, status != nil else { result(error); return }
      capture?.idle(idle)
    case "controlPointer":
      if let args = call.arguments as? [Any], args.count == 2,
        args[0] as? String == capture?.id, let enabled = args[1] as? Bool {
        capture?.control(armed && enabled)
      }
    case "stopPointerCapture":
      if call.arguments as? String == capture?.id {
        capture?.stop()
        capture = nil
      }
    case "captureEdge":
      // Seed the initial estimate once, before the first desktop keyframe.
      // Keep native congestion control free to reduce it on slower links.
      if let trackID = call.arguments as? String,
        let connections = videoPlugin?.peerConnections?.allValues
          as? [RTCPeerConnection],
        let peer = connections.first(where: { pc in
          pc.senders.contains { $0.track?.trackId == trackID }
        })
      {
        _ = peer.setBweMinBitrateBps(nil, currentBitrateBps: 4_000_000, maxBitrateBps: nil)
      }
      let display = CGMainDisplayID()
      guard let mode = CGDisplayCopyDisplayMode(display) else { result(nil); return }
      result(max(mode.pixelWidth, mode.pixelHeight))
      return
    case "authorize", "checkHostAccess":
      guard available else { result(error); return }
      let prompt = call.method == "authorize"
      let requested = call.arguments as? Bool == true
      let screen = CGPreflightScreenCaptureAccess() || (prompt && CGRequestScreenCaptureAccess())
      let input =
        requested && screen && (CGPreflightPostEventAccess() || (prompt && CGRequestPostEventAccess()))
      result(["screen": screen, "input": input])
      return
    case "arm":
      guard available && status != nil && CGPreflightPostEventAccess() && CGPreflightScreenCaptureAccess() else {
        result(error)
        return
      }
      armed = true
    case "disarm", "release":
      releaseInput()
      if call.method == "disarm" { armed = false }
    default:
      guard armed else {
        result(error)
        return
      }
      switch call.method {
      case "input":
        if let a = call.arguments as? [Any], let op = a.first as? String {
          if (op == "pointer" || op == "drag"), a.count == 4, let x = a[1] as? Double, let y = a[2] as? Double,
            let b = a[3] as? Int, x.isFinite, y.isFinite, (0...1).contains(x), (0...1).contains(y),
            (0...127).contains(b)
          {
            capture?.pointerMoved()
            let frame = CGDisplayBounds(CGMainDisplayID())
            pointer(
              CGPoint(
                x: frame.minX + x * (frame.width - 1), y: frame.minY + y * (frame.height - 1)), b,
              dragging: op == "drag")
          } else if op == "key", a.count == 3, let code = a[1] as? Int, let down = a[2] as? Bool {
            key(code, down)
          }
        }
      case "shortcut":
        let k: CGKeyCode = call.arguments as? String == "c" ? 8 : 9
        for down in [true, false] {
          let event = CGEvent(keyboardEventSource: nil, virtualKey: k, keyDown: down)
          event?.flags = .maskCommand
          event?.post(tap: .cghidEventTap)
        }
      case "copied":
        let board = NSPasteboard.general
        ScreenClipboard.handle(
          FlutterMethodCall(methodName: "readMedia", arguments: nil),
          { value in
            if let bytes = value as? FlutterStandardTypedData, let kind = Self.mediaType(bytes.data)
            {
              result(["kind": kind, "bytes": bytes])
            } else if let text = board.string(forType: .string),
              text.utf8.count <= ScreenClipboard.limit
            {
              result(["kind": "text", "bytes": FlutterStandardTypedData(bytes: Data(text.utf8))])
            } else {
              result(nil)
            }
          }, board)
        return
      case "pasteMedia":
        guard let bytes = call.arguments as? FlutterStandardTypedData,
          let kind = Self.mediaType(bytes.data)
        else {
          result(error)
          return
        }
        ScreenClipboard.handle(
          FlutterMethodCall(methodName: "writeMedia", arguments: ["kind": kind, "bytes": bytes]),
          result, .general)
        return
      default:
        result(FlutterMethodNotImplemented)
        return
      }
    }
    result(nil)
  }
  private static func mediaType(_ data: Data) -> String? {
    let a = Array(data.prefix(12))
    guard a.count >= 12 else { return nil }
    if a.starts(with: [137, 80, 78, 71]) { return "png" }
    if a.starts(with: [255, 216, 255]) { return "jpg" }
    if a.starts(with: "GIF8".utf8) { return "gif" }
    if a.starts(with: "RIFF".utf8) {
      if a[8...].starts(with: "WEBP".utf8) { return "webp" }
      if a[8...].starts(with: "WAVE".utf8) { return "wav" }
    }
    if a[4...].starts(with: "ftyp".utf8) {
      if a[8...].starts(with: "qt".utf8) { return "mov" }
      if a[8...].starts(with: "M4A".utf8) { return "m4a" }
      return "mp4"
    }
    if a.starts(with: "ID3".utf8) || (a[0] == 255 && a[1] & 224 == 224) { return "mp3" }
    return nil
  }
  private func releaseInput() {
    if buttons != 0 { pointer(last, 0) }
    for code in Array(held) { key(code, false) }
    previousClick = nil
  }
  private var flags: CGEventFlags {
    var f = CGEventFlags()
    for c in held {
      switch c {
      case 0xffe1, 0xffe2: f.insert(.maskShift)
      case 0xffe3, 0xffe4: f.insert(.maskControl)
      case 0xffe9, 0xffea: f.insert(.maskAlternate)
      case 0xffeb, 0xffec: f.insert(.maskCommand)
      default: break
      }
    }
    return f
  }
  private func pointer(_ position: CGPoint, _ mask: Int, dragging: Bool = false) {
    let specs: [(Int, CGMouseButton, CGEventType, CGEventType, CGEventType)] = [
      (1, .left, .leftMouseDown, .leftMouseUp, .leftMouseDragged),
      (4, .right, .rightMouseDown, .rightMouseUp, .rightMouseDragged),
      (2, .center, .otherMouseDown, .otherMouseUp, .otherMouseDragged),
    ]
    func post(_ type: CGEventType, _ button: CGMouseButton, _ count: Int) {
      let e = CGEvent(
        mouseEventSource: nil, mouseType: type, mouseCursorPosition: position, mouseButton: button)
      e?.flags = flags
      if count > 0 { e?.setIntegerValueField(.mouseEventClickState, value: Int64(count)) }
      if type == .leftMouseDragged || type == .rightMouseDragged || type == .otherMouseDragged {
        e?.setIntegerValueField(.mouseEventDeltaX, value: Int64(position.x.rounded() - last.x.rounded()))
        e?.setIntegerValueField(.mouseEventDeltaY, value: Int64(position.y.rounded() - last.y.rounded()))
      }
      e?.post(tap: .cghidEventTap)
    }
    if position != last {
      if let spec = specs.first(where: { buttons & $0.0 != 0 }) {
        post(spec.4, spec.1, previousClick?.3 ?? 1)
      } else {
        post(.mouseMoved, .left, 0)
      }
      last = position
    }
    for (bit, button, down, up, _) in specs where (buttons ^ mask) & bit != 0 {
      if mask & bit != 0 {
        let now = ProcessInfo.processInfo.systemUptime
        var n = 1
        // AppKit treats a second title-bar click as zoom/minimize, even if
        // a drag follows it. A trackpad drag starts its own press instead.
        if !dragging, let prior = previousClick, prior.0 == bit, now - prior.2 < NSEvent.doubleClickInterval,
          hypot(position.x - prior.1.x, position.y - prior.1.y) < 5
        {
          n = min(3, prior.3 + 1)
        }
        previousClick = dragging ? nil : (bit, position, now, n)
        post(down, button, n)
      } else {
        post(up, button, previousClick?.3 ?? 1)
      }
    }
    buttons = mask & 7
    if mask & 120 != 0 {
      let v: Int32 = mask & 8 != 0 ? 1 : mask & 16 != 0 ? -1 : 0
      let h: Int32 = mask & 32 != 0 ? 1 : mask & 64 != 0 ? -1 : 0
      let e = CGEvent(
        scrollWheelEvent2Source: nil, units: .line, wheelCount: 2, wheel1: v, wheel2: h, wheel3: 0)
      e?.flags = flags
      e?.post(tap: .cghidEventTap)
    }
  }
  private static let codes: [Int: CGKeyCode] = {
    var keys: [Int: CGKeyCode] = [
      0xff08: 51, 0xff09: 48, 0xff0d: 36, 0xff1b: 53, 0xffff: 117, 0xff50: 115, 0xff51: 123,
      0xff52: 126, 0xff53: 124, 0xff54: 125, 0xff55: 116, 0xff56: 121, 0xff57: 119, 0xffe1: 56,
      0xffe2: 60, 0xffe3: 59, 0xffe4: 62, 0xffe9: 58, 0xffea: 61, 0xffeb: 55, 0xffec: 54,
      0xff8d: 76, 32: 49, 96: 50,
    ]
    let fn: [CGKeyCode] = [122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111]
    for (i, key) in fn.enumerated() { keys[0xffbe + i] = key }
    for (i, s) in "asdfhgzxcv_bqwerty123465=97-80]ou[ip_lj'k;\\,/nm.".unicodeScalars.enumerated()
    where s.value != 95 {
      keys[Int(s.value)] = CGKeyCode(i)
    }
    return keys
  }()
  private func key(_ code: Int, _ down: Bool) {
    guard code >= 0, code <= 0x0110_ffff else { return }
    if down {
      if held.count >= 128 { return }
      held.insert(code)
    } else if held.remove(code) == nil {
      return
    }
    let normalized = (65...90).contains(code) ? code + 32 : code
    let physical = Self.codes[normalized]
    let scalar = Unicode.Scalar(code & 0x00ff_ffff)
    if physical == nil && (code < 32 || (0xff00...0xffff).contains(code) || scalar == nil) {
      return
    }
    guard let e = CGEvent(keyboardEventSource: nil, virtualKey: physical ?? 0, keyDown: down) else {
      return
    }
    e.flags = flags
    if let scalar, code < 0xff00 || code >= 0x1000000,
      flags.intersection([.maskCommand, .maskControl, .maskAlternate]).isEmpty
    {
      let chars = Array(String(scalar).utf16)
      e.keyboardSetUnicodeString(stringLength: chars.count, unicodeString: chars)
    }
    e.post(tap: .cghidEventTap)
  }
}
