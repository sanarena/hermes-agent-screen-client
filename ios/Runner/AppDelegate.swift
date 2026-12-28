import Flutter
import UIKit
import UniformTypeIdentifiers
import UserNotifications

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate, UIDocumentPickerDelegate
{
  private var tasks = [Int: UIBackgroundTaskIdentifier]()
  private var serial = 0
  private func expire(_ key: Int) {
    if let id = tasks.removeValue(forKey: key) { UIApplication.shared.endBackgroundTask(id) }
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
    windows = bridge
    bridge.setMethodCallHandler { [weak self] call, result in
      guard let self else {
        result(nil)
        return
      }
      switch call.method {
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
    let files = FlutterMethodChannel(
      name: "dev.hermesscreens/files", binaryMessenger: registrar.messenger())
    files.setMethodCallHandler { [weak self] call, reply in
      guard let self else {
        reply(nil)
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
      let picker: UIDocumentPickerViewController
      if call.method == "pick" {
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
      if call.method == "readMedia" {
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
        if available.contains("public.file-url"), let url = board.url, url.isFileURL {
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
      } else if call.method == "writeMedia",
        let item = call.arguments as? [String: Any],
        let bytes = item["bytes"] as? FlutterStandardTypedData,
        let kind = item["kind"] as? String, bytes.data.count <= limit,
        let type = formats.first(where: { $0.0 == kind })?.1
      {
        board.setItems([[type: bytes.data]], options: [.localOnly: true])
        result(nil)
      } else {
        result(failure)
      }
    }
  }
}
