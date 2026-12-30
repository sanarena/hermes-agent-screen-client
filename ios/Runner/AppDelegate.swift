import Flutter
import UIKit
import QuickLook
import UniformTypeIdentifiers
import UserNotifications

#if compiler(>=6.4) && canImport(ScreenCaptureKit)
  import ScreenCaptureKit
  import CoreImage
#endif

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate, UIDocumentPickerDelegate, QLPreviewControllerDataSource, QLPreviewControllerDelegate
{
  private var fileRevision: Int?
  private var fileDrops: ScreenFileDrops?
  private var tasks = [Int: UIBackgroundTaskIdentifier]()
  private var serial = 0
  private func expire(_ key: Int) {
    if let id = tasks.removeValue(forKey: key) { UIApplication.shared.endBackgroundTask(id) }
  }
  private var previewURL: NSURL?
  func numberOfPreviewItems(in controller: QLPreviewController) -> Int { previewURL == nil ? 0 : 1 }
  func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem {
    previewURL!
  }
  func previewControllerDidDismiss(_ controller: QLPreviewController) {
    previewURL = nil
    let callback = result
    result = nil
    callback?(nil)
  }
  private var exporting = false
  private var result: FlutterResult?
  private var windows: FlutterMethodChannel?
  private var ready = false
  private var pending: String?
  func shortcut(_ item: UIApplicationShortcutItem) {
    guard item.type == "screen", let id = item.userInfo?["id"] as? String else { return }
    if ready { windows?.invokeMethod("favorite", arguments: id) } else { pending = id }
  }
  func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
    let reply = result
    result = nil
    if exporting {
      reply?(FlutterError(code: "cancelled", message: "Save canceled", details: nil))
    } else {
      reply?(nil)
    }
  }
  func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL])
  {
    let reply = result
    result = nil
    reply?(urls.map { $0.path })
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "ScreenMedia")!
    let bridge = FlutterMethodChannel(
      name: "dev.hermesscreens/windows", binaryMessenger: registrar.messenger())
    #if compiler(>=6.4) && canImport(ScreenCaptureKit)
      if #available(iOS 27.0, *) {
        let sharing = FlutterMethodChannel(
          name: "dev.hermesscreens/share", binaryMessenger: registrar.messenger())
        let broadcaster = PhoneBroadcast(sharing)
        sharing.setMethodCallHandler { call, result in
          broadcaster.handle(call, result)
        }
      }
    #endif
    windows = bridge
    bridge.setMethodCallHandler { [weak self] call, result in
      guard let self else {
        result(nil)
        return
      }
      switch call.method {
      case "cpu": result(Processor.counters())
      case "ready":
        self.ready = true
        result(self.pending)
        self.pending = nil
      case "favorites":
        let list = call.arguments as? [[String: String]] ?? []
        UIApplication.shared.shortcutItems = list.prefix(4).map {
          UIApplicationShortcutItem(
            type: "screen", localizedTitle: $0["title"] ?? "Screen", localizedSubtitle: $0["host"],
            icon: UIApplicationShortcutIcon(systemImageName: "display"),
            userInfo: ["id": ($0["id"] ?? "") as NSString])
        }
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
      default: result(FlutterMethodNotImplemented)
      }
    }
    fileDrops = ScreenFileDrops(registrar)
    let files = FlutterMethodChannel(
      name: "dev.hermesscreens/files", binaryMessenger: registrar.messenger())
    files.setMethodCallHandler { [weak self] call, reply in
      guard let self else {
        reply(nil)
        return
      }
      if call.method == "readFiles" {
        guard let drops = self.fileDrops else { reply(nil); return }
        drops.paste(reply)
        return
      }
      if call.method == "writeFiles" {
        let board = UIPasteboard.general
        guard UIApplication.shared.applicationState == .active,
          let data = call.arguments as? [String: Any], let paths = data["paths"] as? [String],
          !paths.isEmpty, (data["revision"] as? Int).map({ $0 == board.changeCount }) ?? true
        else { reply(false); return }
        let providers = ScreenFileDrops.providers(paths)
        guard providers.count == paths.count else { reply(false); return }
        board.setItemProviders(providers, localOnly: true, expirationDate: Date(timeIntervalSinceNow: 1800))
        self.fileRevision = board.changeCount
        reply(true)
        return
      }
      if call.method == "count" { reply(UIPasteboard.general.changeCount); return }
      if call.method == "syncAllowed" {
        let board = UIPasteboard.general
        reply(UIApplication.shared.applicationState == .active && board.numberOfItems == 1
              && self.fileRevision != board.changeCount && !board.types.contains("public.file-url"))
        return
      }
      if call.method == "replaceText" {
        let board = UIPasteboard.general
        guard UIApplication.shared.applicationState == .active,
          let a = call.arguments as? [String: Any], a["count"] as? Int == board.changeCount,
          let text = a["text"] as? String else { reply(nil); return }
        board.setItems([["public.utf8-plain-text": text]], options: [.localOnly: true])
        reply(board.changeCount)
        return
      }
      if call.method == "grace" {
        self.serial += 1
        let key = self.serial
        let app = UIApplication.shared
        let id = app.beginBackgroundTask(withName: "Return screen control") { [weak self] in
          self?.expire(key)
        }
        guard id != .invalid else {
          reply(nil)
          return
        }
        self.tasks[key] = id
        let budget = Int(min(30, max(0, app.backgroundTimeRemaining - 5)))
        reply(["id": key, "limit": budget])
        return
      }
      if call.method == "endGrace", let key = call.arguments as? Int {
        self.expire(key)
        reply(nil)
        return
      }
      guard self.result == nil,
        let root = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first(
          where: { $0.activationState == .foregroundActive })?.keyWindow?.rootViewController
      else {
        reply(FlutterError(code: "busy", message: "Files unavailable", details: nil))
        return
      }
      if call.method == "quickLook", let path = call.arguments as? String {
        self.previewURL = URL(fileURLWithPath: path) as NSURL
        self.result = reply
        let viewer = QLPreviewController()
        viewer.dataSource = self
        viewer.delegate = self
        root.present(viewer, animated: true)
        return
      }
      let picker: UIDocumentPickerViewController
      if call.method == "pickKey" || call.method == "pickFiles" {
        picker = UIDocumentPickerViewController(forOpeningContentTypes: [.data], asCopy: true)
        picker.allowsMultipleSelection = call.method == "pickFiles"
      } else if call.method == "pick" {
        picker = UIDocumentPickerViewController(
          forOpeningContentTypes: [.item, .folder], asCopy: true)
        picker.allowsMultipleSelection = true
      } else if call.method == "export", let path = call.arguments as? String {
        picker = UIDocumentPickerViewController(
          forExporting: [URL(fileURLWithPath: path)], asCopy: true)
      } else {
        reply(FlutterMethodNotImplemented)
        return
      }
      self.exporting = call.method == "export"
      self.result = reply
      picker.delegate = self
      root.present(picker, animated: true)
    }
    let media = FlutterMethodChannel(
      name: "dev.hermesscreens/media", binaryMessenger: registrar.messenger())
    media.setMethodCallHandler { call, result in
      let board = UIPasteboard.general
      let formats = [
        ("gif", "com.compuserve.gif"), ("webp", "org.webmproject.webp"),
        ("mov", "com.apple.quicktime-movie"), ("mp4", "public.mpeg-4"),
        ("m4a", "public.mpeg-4-audio"), ("wav", "com.microsoft.waveform-audio"),
        ("mp3", "public.mp3"), ("png", "public.png"), ("jpg", "public.jpeg"),
      ]
      let limit = 24 * 1024 * 1024
      let failure = FlutterError(
        code: "media", message: "Choose one supported image, video or audio file up to 24 MB.",
        details: nil)
      if call.method == "readMedia" || call.method == "readInline" {
        if board.numberOfItems > 1 {
          result(failure)
          return
        }
        let available = Set(board.types)
        func send(_ bytes: Data) {
          if bytes.count > limit {
            result(failure)
            return
          }
          result(FlutterStandardTypedData(bytes: bytes))
        }
        for (_, type) in formats where available.contains(type) {
          if let bytes = board.data(forPasteboardType: type) {
            send(bytes)
            return
          }
        }
        if board.hasImages, let image = board.image, let bytes = image.pngData() {
          send(bytes)
          return
        }
        if call.method == "readMedia", available.contains("public.file-url"), let url = board.url, url.isFileURL {
          guard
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
        result(nil)
      } else if (call.method == "writeMedia" || call.method == "writeInline"),
        let item = call.arguments as? [String: Any],
        let bytes = item["bytes"] as? FlutterStandardTypedData,
        let kind = item["kind"] as? String, bytes.data.count <= limit,
        let type = formats.first(where: { $0.0 == kind })?.1
      {
        let sync = call.method == "writeInline"
        if sync && (UIApplication.shared.applicationState != .active ||
          item["count"] as? Int != board.changeCount) { result(nil); return }
        board.setItems([[type: bytes.data]], options: [.localOnly: true])
        result(sync ? board.changeCount : nil)
      } else {
        result(failure)
      }
    }
  }
}

#if compiler(>=6.4) && canImport(ScreenCaptureKit)
  @available(iOS 27.0, *)
  private final class PhoneBroadcast: NSObject, SCContentSharingPickerObserver, SCStreamDelegate,
    SCStreamOutput
  {
    private let channel: FlutterMethodChannel
    private let picker = SCContentSharingPicker.shared
    private let work = DispatchQueue(label: "dev.hermesscreens.encode", qos: .userInitiated)
    private let context = CIContext(options: [.cacheIntermediates: false])
    private var stream: SCStream?
    private var startup: FlutterResult?
    // Access to the most recent sample is confined to the capture queue.
    private var latest: CVPixelBuffer?
    private weak var sampleSource: SCStream?
    private let rgb = CGColorSpaceCreateDeviceRGB()
    private var waiting: (source: SCStream, reply: FlutterResult)?
    private var sequence: UInt64 = 0
    init(_ channel: FlutterMethodChannel) {
      self.channel = channel
      super.init()
    }
    func handle(_ call: FlutterMethodCall, _ result: @escaping FlutterResult) {
      switch call.method {
      case "available": result(picker.isAvailable)
      case "start":
        guard stream == nil, startup == nil, picker.isAvailable else {
          result(FlutterError(code: "busy", message: "Screen capture unavailable", details: nil))
          return
        }
        startup = result
        picker.add(self)
        picker.isActive = true
        if call.arguments as? Bool == true {
          picker.presentForCurrentApplication()
        } else {
          picker.present()
        }
      case "stop":
        finish()
        result(nil)
      case "frame":
        guard let current = stream else {
          result(FlutterError(code: "ended", message: "Sharing ended", details: nil))
          return
        }
        work.async { [self] in
          if sampleSource === current, let image = latest {
            latest = nil
            encode(image, from: current, reply: result)
            return
          }
          // Keep one request parked until the next sample. Polling at
          // 60 Hz wastes power on a static screen and can miss the next tick.
          guard waiting == nil else {
            DispatchQueue.main.async { result(nil) }
            return
          }
          sequence &+= 1
          let ticket = sequence
          waiting = (current, result)
          work.asyncAfter(deadline: .now() + .milliseconds(400)) { [weak self] in
            guard let self, self.sequence == ticket else { return }
            self.cancelWait()
          }
        }
      default: result(FlutterMethodNotImplemented)
      }
    }
    // All reads and writes to waiting and latest run on the capture queue.
    private func cancelWait() {
      guard let request = waiting else { return }
      waiting = nil
      DispatchQueue.main.async { request.reply(nil) }
    }
    private func encode(_ buffer: CVPixelBuffer, from current: SCStream, reply: @escaping FlutterResult) {
      let packet: [String: Any]? = autoreleasepool {
        let source = CIImage(cvPixelBuffer: buffer)
        let ratio = min(1.0, 1440.0 / max(source.extent.width, source.extent.height))
        let scaled = source.transformed(by: CGAffineTransform(scaleX: ratio, y: ratio))
        let rect = scaled.extent.integral
        guard
          let jpeg = context.jpegRepresentation(
            of: scaled.cropped(to: rect), colorSpace: rgb,
            options: [
              kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.78
            ])
        else { return nil }
        return [
          "width": Int(rect.width), "height": Int(rect.height),
          "jpeg": FlutterStandardTypedData(bytes: jpeg),
        ]
      }
      DispatchQueue.main.async { reply(current === self.stream ? packet : nil) }
    }
    private func finish(_ error: Error? = nil, cancelled: Bool = false) {
      picker.remove(self)
      picker.isActive = false
      let current = stream
      stream = nil
      current?.stopCapture { _ in }
      work.async {
        self.cancelWait()
        self.latest = nil
        self.sampleSource = nil
      }
      let reply = startup
      startup = nil
      if let error {
        let code = (error as NSError).code
        reply?(
          FlutterError(
            code: "capture", message: "iOS could not start screen sharing (\(code)).", details: nil)
        )
      } else {
        reply?(
          FlutterError(
            code: cancelled ? "cancelled" : "stopped",
            message: cancelled ? "Screen sharing cancelled." : "Screen sharing stopped.",
            details: nil))
      }
    }
    func contentSharingPicker(_ picker: SCContentSharingPicker, didCancelFor stream: SCStream?) {
      DispatchQueue.main.async {
        if self.startup != nil { self.finish(cancelled: true) }
      }
    }
    func contentSharingPickerStartDidFailWithError(_ error: Error) {
      DispatchQueue.main.async { self.finish(error) }
    }
    func contentSharingPicker(
      _ picker: SCContentSharingPicker, didUpdateWith filter: SCContentFilter, for stream: SCStream?
    ) {
      DispatchQueue.main.async { [self] in
        guard startup != nil, self.stream == nil else { return }
        let config = SCStreamConfiguration()
        let capture = SCStream(filter: filter, configuration: config, delegate: self)
        self.stream = capture
        work.async { self.sampleSource = capture }
        do {
          try capture.addStreamOutput(self, type: .screen, sampleHandlerQueue: work)
          capture.startCapture { error in
            DispatchQueue.main.async {
              guard self.stream === capture else { return }
              if let error {
                self.finish(error)
                return
              }
              let reply = self.startup
              self.startup = nil
              reply?(nil)
            }
          }
        } catch { finish(error) }
      }
    }
    func stream(
      _ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType
    ) {
      if sampleSource === stream, type == .screen, sample.isValid, let image = sample.imageBuffer {
        if let request = waiting, request.source === stream {
          waiting = nil
          encode(image, from: stream, reply: request.reply)
        } else {
          latest = image
        }
      }
    }
    func stream(_ stream: SCStream, didStopWithError error: Error) {
      DispatchQueue.main.async {
        guard self.stream === stream else { return }
        let pending = self.startup != nil
        self.finish(error)
        if !pending { self.channel.invokeMethod("ended", arguments: nil) }
      }
    }
  }
#endif

// File representations are valid only during the provider callback. Make
// bounded private copies there, before passing any paths to Flutter.
private final class ScreenFileDrops: NSObject, UIDropInteractionDelegate, UIDragInteractionDelegate {
  private let channel: FlutterMethodChannel
  private weak var view: UIView?
  private var owner = 0
  private var enabled = false
  private var shelf: CGRect = .zero
  private var paths: [String] = []

  init(_ registrar: FlutterPluginRegistrar) {
    channel = FlutterMethodChannel(name: "dev.hermesscreens/sftp-drag", binaryMessenger: registrar.messenger())
    super.init()
    channel.setMethodCallHandler { [weak self, weak controller = registrar.viewController] call, reply in
      guard let self else { reply(nil); return }
      if call.method == "enabled" {
        self.owner += 1
        self.enabled = call.arguments as? Bool == true
        self.paths = []
        if self.enabled, let view = controller?.view ?? UIApplication.shared.connectedScenes
          .compactMap({ $0 as? UIWindowScene }).first(where: { $0.activationState == .foregroundActive })?.keyWindow?.rootViewController?.view,
          self.view !== view {
          self.view = view
          view.addInteraction(UIDropInteraction(delegate: self))
          let drag = UIDragInteraction(delegate: self)
          drag.isEnabled = true
          view.addInteraction(drag)
        }
      } else if call.method == "shelf", let data = call.arguments as? [String: Any],
        let rect = data["rect"] as? [Double], rect.count == 4 {
        self.shelf = CGRect(x: rect[0], y: rect[1], width: rect[2], height: rect[3])
        self.paths = data["paths"] as? [String] ?? []
      } else { reply(FlutterMethodNotImplemented); return }
      reply(nil)
    }
  }

  static func providers(_ paths: [String]) -> [NSItemProvider] {
    paths.compactMap { path in
      let url = URL(fileURLWithPath: path)
      let provider = NSItemProvider(contentsOf: url)
      provider?.suggestedName = url.lastPathComponent
      return provider
    }
  }
  func dragInteraction(_ interaction: UIDragInteraction, itemsForBeginning session: UIDragSession) -> [UIDragItem] {
    guard enabled, let source = interaction.view, shelf.contains(session.location(in: source)) else { return [] }
    return Self.providers(paths).map { UIDragItem(itemProvider: $0) }
  }
  func dropInteraction(_ interaction: UIDropInteraction, canHandle session: UIDropSession) -> Bool {
    enabled && session.localDragSession == nil && session.items.count <= 1024 &&
      session.items.allSatisfy { Self.fileType($0.itemProvider) != nil }
  }
  func dropInteraction(_ interaction: UIDropInteraction, sessionDidUpdate session: UIDropSession) -> UIDropProposal {
    UIDropProposal(operation: enabled ? .copy : .cancel)
  }
  func dropInteraction(_ interaction: UIDropInteraction, performDrop session: UIDropSession) {
    guard enabled else { return }
    let id = owner
    stage(session.items.map { $0.itemProvider }) { [weak self] value in
      guard let paths = value as? [String] else {
        if self?.owner == id { self?.channel.invokeMethod("dropFailed", arguments: nil) }
        return
      }
      guard let self, self.enabled, self.owner == id else {
        for path in paths { try? FileManager.default.removeItem(atPath: path) }
        return
      }
      self.channel.invokeMethod("drop", arguments: paths)
    }
  }
  func paste(_ reply: @escaping FlutterResult) {
    let board = UIPasteboard.general
    guard UIApplication.shared.applicationState == .active else { reply(nil); return }
    let providers = board.itemProviders
    guard !providers.isEmpty, providers.allSatisfy({
      ($0.suggestedName != nil || $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)) &&
        Self.fileType($0) != nil
    }) else { reply(nil); return }
    stage(providers, reply)
  }
  static func fileType(_ provider: NSItemProvider) -> String? {
    provider.registeredTypeIdentifiers.first {
      guard let type = UTType($0), !type.conforms(to: .url) else { return false }
      return type.conforms(to: .data) || type.conforms(to: .folder)
    }
  }
  private func stage(_ items: [NSItemProvider], _ reply: @escaping FlutterResult) {
    let fm = FileManager.default
    let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    var count = 0
    var remaining = 512 * 1024 * 1024
    func copy(_ src: URL, _ dst: URL, _ depth: Int) throws {
      let info = try src.resourceValues(forKeys: [.isDirectoryKey,.isRegularFileKey,.isSymbolicLinkKey,.fileSizeKey])
      count += 1
      guard depth <= 32, count <= 1024, info.isSymbolicLink != true
        else { throw CocoaError(.fileReadUnsupportedScheme) }
      if info.isDirectory == true {
        try fm.createDirectory(at: dst, withIntermediateDirectories: false)
        for file in try fm.contentsOfDirectory(at: src, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
          try copy(file, dst.appendingPathComponent(file.lastPathComponent), depth + 1)
        }
      } else {
        guard info.isRegularFile == true, let size = info.fileSize, size <= remaining
          else { throw CocoaError(.fileReadTooLarge) }
        remaining -= size
        try fm.copyItem(at: src, to: dst)
      }
    }
    func fail() {
      try? fm.removeItem(at: folder)
      DispatchQueue.main.async { reply(FlutterError(code: "files", message: "Use Send files to choose up to 512 MiB.", details: nil)) }
    }
    func load(_ paths: [String]) {
      if paths.count == items.count { reply(paths); return }
      let provider = items[paths.count]
      guard let type = Self.fileType(provider) else { fail(); return }
      let suggested = provider.suggestedName
      provider.loadFileRepresentation(forTypeIdentifier: type) { url, _ in
        guard let url else { fail(); return }
        do {
          var name = suggested ?? url.lastPathComponent
          if (name as NSString).pathExtension.isEmpty && !url.pathExtension.isEmpty {
            name += "." + url.pathExtension
          }
          guard !name.isEmpty, !name.hasPrefix("."), !name.contains("/"), !name.contains("\\")
            else { fail(); return }
          let dst = folder.appendingPathComponent(name)
          try copy(url, dst, 1)
          DispatchQueue.main.async { load(paths + [dst.path]) }
        } catch { fail() }
      }
    }
    guard (1...1024).contains(items.count) else { fail(); return }
    do { try fm.createDirectory(at: folder, withIntermediateDirectories: false); load([]) }
    catch { fail() }
  }
}
