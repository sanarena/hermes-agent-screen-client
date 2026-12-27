import Flutter
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "ScreenMedia")!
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
