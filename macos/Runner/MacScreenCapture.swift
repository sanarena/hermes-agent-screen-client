import AppKit
import FlutterMacOS
import ScreenCaptureKit
import WebRTC
import flutter_webrtc

// Version 1 of the cursor extension uses logical pixels and a top-left
// hotspot. Never send a position back to the controller.
enum HostPointer {
  static func packet(_ cursor: NSCursor) -> Data? {
    let image = cursor.image
    let size = image.size
    guard size.width > 0, size.height > 0,
      let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil)
    else { return nil }
    let scale = min(1, 96 / max(size.width, size.height))
    let w = max(1, Int((size.width * scale).rounded()))
    let h = max(1, Int((size.height * scale).rounded()))
    let x = min(w - 1, max(0, Int((cursor.hotSpot.x * scale).rounded())))
    let y = min(h - 1, max(0, Int((cursor.hotSpot.y * scale).rounded())))
    var data = Data([72, 83, 67, 1, UInt8(w), UInt8(h), UInt8(x), UInt8(y)])
    data.count = 8 + w * h * 4
    let ok = data.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) -> Bool in
      guard
        let bitmap = CGContext(
          data: bytes.baseAddress!.advanced(by: 8), width: w, height: h,
          bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            | CGBitmapInfo.byteOrder32Big.rawValue)
      else { return false }
      bitmap.interpolationQuality = .high
      bitmap.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
      return true
    }
    return ok ? data : nil
  }
}

protocol MacScreenCapture: AnyObject {
  var id: String { get }
  func control(_ enabled: Bool)
  func idle(_ enabled: Bool)
  func pointerMoved()
  func stop()
}

// flutter_webrtc's default display capturer always embeds the system
// cursor. Supply the same NV12 screen source on our own local track so
// switching between Watch and Control doesn't renegotiate the video.
@available(macOS 13.0, *)
final class MacPointerCapture: NSObject, MacScreenCapture, SCStreamOutput, SCStreamDelegate {
  let id: String
  private let channel: FlutterMethodChannel
  private let source: RTCVideoSource
  private let capturer: RTCVideoCapturer
  private let config = SCStreamConfiguration()
  private var stream: SCStream?
  private var timer: Timer?
  private var previous: Data?
  private var activeTicks = 0
  private var controlling = false
  private var idleMode = false
  private let samples = DispatchQueue(label: "dev.hermesscreens.capture", qos: .userInteractive)
  private var forwardFrames = true  // Owned by samples.
  private var updating = false
  private var stopped = false

  init?(id: String, channel: FlutterMethodChannel, plugin: FlutterWebRTCPlugin?) {
    guard let plugin,
      let media = plugin.localStreams?[id] as? RTCMediaStream,
      let factory = plugin.peerConnectionFactory, media.videoTracks.isEmpty
    else { return nil }
    self.id = id
    self.channel = channel
    source = factory.videoSource(forScreenCast: true)
    capturer = RTCVideoCapturer(delegate: source)
    super.init()
    media.addVideoTrack(factory.videoTrack(with: source, trackId: UUID().uuidString))
  }

  @MainActor func start() async throws -> Bool {
    let content = try await SCShareableContent.excludingDesktopWindows(
      false, onScreenWindowsOnly: true)
    let main = CGMainDisplayID()
    guard !stopped, let display = content.displays.first(where: { $0.displayID == main }),
      let mode = CGDisplayCopyDisplayMode(main)
    else { return false }
    config.width = mode.pixelWidth
    config.height = mode.pixelHeight
    config.minimumFrameInterval = CMTime(value: 1, timescale: 60)
    config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
    config.showsCursor = true
    let filter = SCContentFilter(display: display, excludingWindows: [])
    let capture = SCStream(filter: filter, configuration: config, delegate: self)
    try capture.addStreamOutput(
      self, type: .screen,
      sampleHandlerQueue: samples)
    stream = capture
    try await capture.startCapture()
    if stopped { try? await capture.stopCapture() }
    return !stopped
  }

  func stream(
    _ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType
  ) {
    guard forwardFrames, type == .screen, let pixels = sample.imageBuffer else { return }
    let frame = RTCVideoFrame(
      buffer: RTCCVPixelBuffer(pixelBuffer: pixels), rotation: ._0,
      timeStampNs: Int64(sample.presentationTimeStamp.seconds * 1e9))
    source.capturer(capturer, didCapture: frame)
  }

  func stream(_ stream: SCStream, didStopWithError error: Error) {
    DispatchQueue.main.async { [weak self] in self?.failed() }
  }

  private func failed() {
    guard !stopped else { return }
    stop()
    channel.invokeMethod("captureEnded", arguments: id)
  }

  func control(_ enabled: Bool) {
    guard !stopped, controlling != enabled else { return }
    controlling = enabled
    timer?.invalidate()
    timer = nil
    previous = nil
    updateCursorMode()
    if enabled {
      pointerMoved()
      sampleShape()
      let clock = Timer(timeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
        self?.sampleShape()
      }
      timer = clock
      RunLoop.main.add(clock, forMode: .common)
    }
  }

  func idle(_ enabled: Bool) {
    guard !stopped, idleMode != enabled else { return }
    idleMode = enabled
    samples.async { [weak self] in self?.forwardFrames = !enabled }
    if enabled { control(false) }
    updateCursorMode()
  }

  // Serialize configuration changes, including rapid hand-back/takeovers.
  private func updateCursorMode() {
    let interval = CMTime(value: 1, timescale: idleMode ? 1 : 60)
    guard let stream, !updating, !stopped,
      config.showsCursor == controlling || config.minimumFrameInterval != interval else { return }
    config.minimumFrameInterval = interval
    updating = true
    config.showsCursor = !controlling
    stream.updateConfiguration(config) { [weak self] error in
      DispatchQueue.main.async {
        guard let self, !self.stopped else { return }
        self.updating = false
        if error != nil { self.failed() } else { self.updateCursorMode() }
      }
    }
  }

  func pointerMoved() {
    activeTicks = 15
  }

  private func sampleShape() {
    // Sample at 30 Hz during motion and animations, 5 Hz while idle.
    // The timer never drives pointer movement on the viewer.
    activeTicks -= 1
    if activeTicks < 0 {
      guard activeTicks <= -6 else { return }
      activeTicks = 0
    }
    guard controlling, let packet = HostPointer.packet(NSCursor.currentSystem ?? .arrow),
      packet != previous
    else { return }
    pointerMoved()
    previous = packet
    channel.invokeMethod("cursorShape", arguments: [id, FlutterStandardTypedData(bytes: packet)])
  }

  func stop() {
    stopped = true
    timer?.invalidate()
    timer = nil
    stream?.stopCapture(completionHandler: nil)
    stream = nil
  }
}
