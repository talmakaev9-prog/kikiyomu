import AVFoundation
import Flutter
import UIKit
import UniformTypeIdentifiers
import UserNotifications
import workmanager_apple

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    // Background check for new web-story chapters (lib/background/background.dart).
    // iOS decides when it runs; the id must match the Dart unique name and
    // BGTaskSchedulerPermittedIdentifiers in Info.plist.
    WorkmanagerPlugin.setPluginRegistrantCallback { registry in
      GeneratedPluginRegistrant.register(with: registry)
    }
    WorkmanagerPlugin.registerPeriodicTask(withIdentifier: "bh-updates", frequency: NSNumber(value: 6 * 60 * 60))
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "KikiyomuNative") {
      NativeBridge.shared.attach(registrar)
    }
  }
}

/// iOS side of lib/core/native.dart (Android: NativeBridge.kt). Same channel,
/// same method names. Android-only ideas answer the way the Dart side expects
/// (no "all files access" to ask for, no battery exemption, no foreground
/// service) so the shared code needs few iOS branches.
final class NativeBridge: NSObject, FlutterSceneLifeCycleDelegate, UIDocumentPickerDelegate {
  static let shared = NativeBridge()

  private var channel: FlutterMethodChannel?
  private var pendingShare: [String: Any]?
  private var pickerDone: (([URL]?) -> Void)?
  private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
  private var savedBrightness: CGFloat?

  func attach(_ registrar: FlutterPluginRegistrar) {
    let ch = FlutterMethodChannel(name: "bookheaven/native", binaryMessenger: registrar.messenger())
    ch.setMethodCallHandler { [weak self] call, result in self?.handle(call, result) }
    channel = ch
    registrar.addSceneDelegate(self)
  }

  // MARK: Files opened with "Open in Kikiyomu" / the share sheet

  func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options connectionOptions: UIScene.ConnectionOptions?) -> Bool {
    if let urls = connectionOptions?.urlContexts.map({ $0.url }), !urls.isEmpty { receive(urls) }
    return false
  }

  func scene(_ scene: UIScene, openURLContexts URLContexts: Set<UIOpenURLContext>) -> Bool {
    receive(URLContexts.map { $0.url })
    return false
  }

  /// Copies opened files out of their sandbox before the system takes them back.
  private func receive(_ urls: [URL]) {
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appendingPathComponent("shared", isDirectory: true)
    try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
    var paths: [String] = []
    for u in urls where u.isFileURL {
      let scoped = u.startAccessingSecurityScopedResource()
      defer { if scoped { u.stopAccessingSecurityScopedResource() } }
      let dest = dir.appendingPathComponent(u.lastPathComponent)
      try? fm.removeItem(at: dest)
      if (try? fm.copyItem(at: u, to: dest)) != nil { paths.append(dest.path) }
    }
    guard !paths.isEmpty else { return }
    let payload: [String: Any] = ["paths": paths]
    pendingShare = payload
    channel?.invokeMethod("share", arguments: payload)
  }

  // MARK: Method calls

  private func handle(_ call: FlutterMethodCall, _ result: @escaping FlutterResult) {
    let a = call.arguments as? [String: Any] ?? [:]
    switch call.method {
    case "getInitialShare": result(pendingShare)
    case "clearShare": pendingShare = nil; result(nil)

    // The library lives in the app's Documents folder (Files → On My iPhone → Kikiyomu).
    case "storageRoot":
      result(FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].path)
    case "hasAllFilesAccess", "requestAllFilesAccess",
         "isIgnoringBatteryOptimizations", "requestIgnoreBatteryOptimizations":
      result(true)
    case "pickFolder": result(nil) // folders outside the app cannot be kept open on iOS
    case "processText": result(false)
    case "secureGet": result(nil) // iOS keys go through flutter_secure_storage (Keychain)
    case "secureSet": result(nil)

    case "pickFiles":
      pickFiles(mimeTypes: a["mimeTypes"] as? [String] ?? [], multiple: a["multiple"] as? Bool ?? true, result)
    case "saveFile":
      saveFile(source: a["sourcePath"] as? String ?? "", name: a["name"] as? String ?? "file", result)

    case "requestNotificationPermission":
      UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { ok, _ in
        DispatchQueue.main.async { result(ok) }
      }
    case "notify":
      let c = UNMutableNotificationContent()
      c.title = a["title"] as? String ?? "Kikiyomu"
      c.body = a["text"] as? String ?? ""
      UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: c, trigger: nil))
      result(nil)

    // No foreground services on iOS: ask for the few minutes iOS allows after
    // the app leaves the screen, so a chunk in flight can finish.
    case "startGenerationService":
      if backgroundTask == .invalid {
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "generation") { [weak self] in self?.endBackgroundTask() }
      }
      result(nil)
    case "updateGenerationService": result(nil)
    case "stopGenerationService": endBackgroundTask(); result(nil)

    case "deviceStatus":
      let d = UIDevice.current
      d.isBatteryMonitoringEnabled = true
      let level = d.batteryLevel < 0 ? 100 : Int(d.batteryLevel * 100)
      // Same scale as Android's PowerManager.THERMAL_STATUS_*: 3 severe, 4 critical.
      let thermal: Int
      switch ProcessInfo.processInfo.thermalState {
      case .nominal: thermal = 0
      case .fair: thermal = 1
      case .serious: thermal = 3
      case .critical: thermal = 4
      @unknown default: thermal = 0
      }
      result(["thermal": thermal, "battery": level, "charging": d.batteryState == .charging || d.batteryState == .full])

    case "openUrl":
      guard let s = a["url"] as? String, let u = URL(string: s) else { result(false); return }
      UIApplication.shared.open(u) { ok in result(ok) }

    case "setBrightness":
      let v = a["value"] as? Double ?? -1
      let screen = UIScreen.main
      if v < 0 {
        if let b = savedBrightness { screen.brightness = b; savedBrightness = nil }
      } else {
        if savedBrightness == nil { savedBrightness = screen.brightness }
        screen.brightness = CGFloat(min(max(v, 0), 1))
      }
      result(nil)

    case "encodeAac":
      let pcm = a["pcmPath"] as? String ?? "", out = a["outPath"] as? String ?? ""
      let rate = a["sampleRate"] as? Int ?? 24000, ch = a["channels"] as? Int ?? 1, bitrate = a["bitrate"] as? Int ?? 64000
      DispatchQueue.global(qos: .userInitiated).async {
        do {
          let r = try AacEncoder.encode(pcmPath: pcm, outPath: out, sampleRate: rate, channels: ch, bitrate: bitrate)
          DispatchQueue.main.async { result(["frames": r.frames, "durationMs": r.durationMs]) }
        } catch {
          DispatchQueue.main.async { result(FlutterError(code: "encode", message: "\(error)", details: nil)) }
        }
      }
    case "decodeAudio":
      let inPath = a["inPath"] as? String ?? "", outPath = a["outPath"] as? String ?? ""
      DispatchQueue.global(qos: .userInitiated).async {
        do {
          let r = try AudioDecoder.decode(inPath: inPath, outPath: outPath)
          DispatchQueue.main.async { result(["sampleRate": r.sampleRate, "channels": r.channels]) }
        } catch {
          DispatchQueue.main.async { result(FlutterError(code: "decode", message: "\(error)", details: nil)) }
        }
      }
    default: result(FlutterMethodNotImplemented)
    }
  }

  private func endBackgroundTask() {
    if backgroundTask != .invalid {
      UIApplication.shared.endBackgroundTask(backgroundTask)
      backgroundTask = .invalid
    }
  }

  // MARK: Document picker

  private var topController: UIViewController? {
    let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
    var vc = scene?.windows.first(where: { $0.isKeyWindow })?.rootViewController ?? scene?.windows.first?.rootViewController
    while let p = vc?.presentedViewController { vc = p }
    return vc
  }

  private func present(_ picker: UIDocumentPickerViewController, _ done: @escaping ([URL]?) -> Void) {
    guard let vc = topController else { done(nil); return }
    pickerDone = done
    picker.delegate = self
    vc.present(picker, animated: true)
  }

  func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
    pickerDone?(urls)
    pickerDone = nil
  }

  func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
    pickerDone?(nil)
    pickerDone = nil
  }

  private func pickFiles(mimeTypes: [String], multiple: Bool, _ result: @escaping FlutterResult) {
    var types = mimeTypes.compactMap { UTType(mimeType: $0) }
    // Types iOS does not know (MOBI, AZW3, FB2…) or "*/*": allow any file.
    if types.count < mimeTypes.count || types.isEmpty { types.append(.item) }
    let picker = UIDocumentPickerViewController(forOpeningContentTypes: types, asCopy: true)
    picker.allowsMultipleSelection = multiple
    present(picker) { urls in result(urls?.map { $0.path } ?? []) }
  }

  private func saveFile(source: String, name: String, _ result: @escaping FlutterResult) {
    // Export under the name Dart chose, not the source file's name.
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("export", isDirectory: true)
    let dest = tmp.appendingPathComponent(name)
    do {
      try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
      try? FileManager.default.removeItem(at: dest)
      try FileManager.default.copyItem(at: URL(fileURLWithPath: source), to: dest)
    } catch {
      result(false)
      return
    }
    present(UIDocumentPickerViewController(forExporting: [dest], asCopy: true)) { urls in
      try? FileManager.default.removeItem(at: dest)
      result(urls != nil)
    }
  }
}

/// PCM s16le -> ADTS AAC-LC, the same output as android/.../AacEncoder.kt
/// (lib/tts/mp4_writer.dart splits the ADTS frames back out).
enum AacEncoder {
  struct Failure: Error, CustomStringConvertible { let description: String }

  static func encode(pcmPath: String, outPath: String, sampleRate: Int, channels: Int, bitrate: Int) throws -> (frames: Int, durationMs: Int) {
    let pcm = try Data(contentsOf: URL(fileURLWithPath: pcmPath))
    let frameCount = pcm.count / (2 * channels)
    var out = Data()
    var frames = 0
    if frameCount > 0 {
      guard let inFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: Double(sampleRate),
                                         channels: AVAudioChannelCount(channels), interleaved: true),
            let inBuf = AVAudioPCMBuffer(pcmFormat: inFormat, frameCapacity: AVAudioFrameCount(frameCount)) else {
        throw Failure(description: "Unsupported PCM format")
      }
      inBuf.frameLength = AVAudioFrameCount(frameCount)
      pcm.withUnsafeBytes { raw in
        memcpy(inBuf.int16ChannelData![0], raw.baseAddress!, frameCount * 2 * channels)
      }
      var desc = AudioStreamBasicDescription(
        mSampleRate: Double(sampleRate), mFormatID: kAudioFormatMPEG4AAC,
        mFormatFlags: UInt32(MPEG4ObjectID.AAC_LC.rawValue), mBytesPerPacket: 0, mFramesPerPacket: 1024,
        mBytesPerFrame: 0, mChannelsPerFrame: UInt32(channels), mBitsPerChannel: 0, mReserved: 0)
      guard let outFormat = AVAudioFormat(streamDescription: &desc),
            let conv = AVAudioConverter(from: inFormat, to: outFormat) else {
        throw Failure(description: "No AAC encoder for \(sampleRate) Hz, \(channels) channel(s)")
      }
      // The encoder only takes certain rates per sample rate (64 kbps is too
      // high for 24 kHz mono): use the closest one at or below the request.
      if let ok = conv.applicableEncodeBitRates?.map({ $0.intValue }), let low = ok.min() {
        conv.bitRate = ok.filter { $0 <= bitrate }.max() ?? low
      } else {
        conv.bitRate = bitrate
      }
      let outBuf = AVAudioCompressedBuffer(format: outFormat, packetCapacity: 64, maximumPacketSize: max(conv.maximumOutputPacketSize, 1536))
      var fed = false
      loop: while true {
        var err: NSError?
        let status = conv.convert(to: outBuf, error: &err) { _, inStatus in
          if fed { inStatus.pointee = .endOfStream; return nil }
          fed = true
          inStatus.pointee = .haveData
          return inBuf
        }
        if status == .error { throw err ?? Failure(description: "AAC encoding failed") }
        for i in 0..<Int(outBuf.packetCount) {
          guard let d = outBuf.packetDescriptions?[i] else { continue }
          let size = Int(d.mDataByteSize)
          out.append(adtsHeader(payload: size, sampleRate: sampleRate, channels: channels))
          out.append(Data(bytes: outBuf.data.advanced(by: Int(d.mStartOffset)), count: size))
          frames += 1
        }
        switch status {
        case .endOfStream, .inputRanDry: break loop
        default: continue
        }
      }
    }
    try out.write(to: URL(fileURLWithPath: outPath), options: .atomic)
    return (frames, frames * 1024 * 1000 / sampleRate)
  }

  private static let rates = [96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050, 16000, 12000, 11025, 8000, 7350]

  static func adtsHeader(payload: Int, sampleRate: Int, channels: Int) -> Data {
    let len = payload + 7
    let freq = rates.firstIndex(of: sampleRate) ?? 6
    let profile = 1 // AAC LC (object type 2, minus one)
    return Data([
      0xFF, 0xF1,
      UInt8((profile << 6) | (freq << 2) | (channels >> 2)),
      UInt8(((channels & 3) << 6) | (len >> 11)),
      UInt8((len >> 3) & 0xFF),
      UInt8(((len & 7) << 5) | 0x1F),
      0xFC,
    ])
  }
}

/// Any audio file iOS can read (MP3, AAC/M4A, FLAC, WAV, CAF…) -> s16le PCM,
/// interleaved when stereo. Same output as android/.../AudioDecoder.kt.
enum AudioDecoder {
  static func decode(inPath: String, outPath: String) throws -> (sampleRate: Int, channels: Int) {
    let file = try AVAudioFile(forReading: URL(fileURLWithPath: inPath))
    let format = file.processingFormat // float32, one buffer per channel
    let channels = Int(format.channelCount)
    guard let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 65536) else {
      throw AacEncoder.Failure(description: "Cannot read this audio")
    }
    FileManager.default.createFile(atPath: outPath, contents: nil)
    let out = try FileHandle(forWritingTo: URL(fileURLWithPath: outPath))
    defer { try? out.close() }
    while file.framePosition < file.length {
      try file.read(into: buf)
      let n = Int(buf.frameLength)
      if n == 0 { break }
      var samples = [Int16](repeating: 0, count: n * channels)
      for c in 0..<channels {
        let src = buf.floatChannelData![c]
        for i in 0..<n {
          samples[i * channels + c] = Int16(max(-1, min(1, src[i])) * 32767)
        }
      }
      samples.withUnsafeBytes { out.write(Data($0)) }
    }
    return (Int(format.sampleRate), channels)
  }
}
