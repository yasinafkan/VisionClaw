import AVFoundation
import CoreImage
import Darwin
import Foundation
import ImageIO
import UIKit

private enum GeminiLiveSessionError: LocalizedError {
  case invalidUTF8Payload

  var errorDescription: String? {
    "Serialized JSON payload was not valid UTF-8."
  }
}

struct AudioConversionError: LocalizedError {
  let message: String
  var errorDescription: String? { message }
}

private final class AudioDropReporter: @unchecked Sendable {
  private let lock = NSLock()
  private var pendingCount = 0
  private var notificationScheduled = false

  func recordDrop() -> Bool {
    lock.lock()
    defer { lock.unlock() }
    pendingCount += 1
    guard !notificationScheduled else { return false }
    notificationScheduled = true
    return true
  }

  func takePendingCount() -> Int {
    lock.lock()
    defer { lock.unlock() }
    let count = pendingCount
    pendingCount = 0
    notificationScheduled = false
    return count
  }
}

@MainActor
final class GeminiLiveSession {
  struct AudioDiagnostics: Equatable {
    var microphoneLevel: Float = 0
    var sentPackets = 0
    var receivedPackets = 0
    var droppedPackets = 0
    var lastError: String?
  }

  private struct OutgoingMessage {
    let payload: String
    let isAudio: Bool
  }

  private enum AudioCaptureEvent {
    case audio(Data)
    case failure(String)
  }

  var onCaption: ((String, Bool) -> Void)?
  var onCommandToStop: (() -> Void)?
  var onReconnecting: ((Bool) -> Void)?
  var onAudioDiagnostics: ((AudioDiagnostics) -> Void)?

  private let endpoint = URL(string:
    "wss://generativelanguage.googleapis.com/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent")
  private let model = "gemini-4-live"
  private let microphoneClaimID = UUID()
  private let audioEngine = AVAudioEngine()
  private let player = AVAudioPlayerNode()
  private let ciContext = CIContext()
  private let audioDropReporter = AudioDropReporter()
  private var socket: URLSessionWebSocketTask?
  private var receiveTask: Task<Void, Never>?
  private var reconnectTask: Task<Void, Never>?
  private var sendQueueTask: Task<Void, Never>?
  private var sendQueueContinuation: AsyncStream<OutgoingMessage>.Continuation?
  private var audioCaptureTask: Task<Void, Never>?
  private var audioCaptureContinuation: AsyncStream<AudioCaptureEvent>.Continuation?
  private var audioEngineConfigurationObserver: NSObjectProtocol?
  private var audioRouteChangeObserver: NSObjectProtocol?
  private var inputTapInstalled = false
  private var playerAttached = false
  private var hasActiveAudioSession = false
  private var wantsSession = false
  private var audioStartGeneration = 0
  private var setupComplete = false
  private var connectionGeneration = 0
  private var lastVideoFrameAt: TimeInterval = 0
  private var lastMicrophoneLevelUpdateAt: TimeInterval = 0
  private var lastDiagnosticsUpdateAt: TimeInterval = 0
  private var audioDiagnostics = AudioDiagnostics()

  var isConnected: Bool { setupComplete && socket?.state == .running }
  var isActiveSession: Bool { wantsSession }

  func start() async throws {
    guard !wantsSession else { return }
    guard GeminiConfig.isConfigured else {
      throw NSError(
        domain: "GeminiLiveSession",
        code: 1,
        userInfo: [NSLocalizedDescriptionKey: "Add a Gemini API key in Settings."]
      )
    }
    guard MicrophoneCaptureCoordinator.claim(microphoneClaimID) else {
      throw NSError(
        domain: "GeminiLiveSession",
        code: 7,
        userInfo: [NSLocalizedDescriptionKey: "The microphone is already in use."]
      )
    }

    wantsSession = true
    audioStartGeneration &+= 1
    let generation = audioStartGeneration
    audioDiagnostics = AudioDiagnostics()
    onAudioDiagnostics?(audioDiagnostics)

    do {
      guard await requestMicrophonePermission(), wantsSession,
            generation == audioStartGeneration else {
        throw NSError(
          domain: "GeminiLiveSession",
          code: 5,
          userInfo: [NSLocalizedDescriptionKey: "Allow microphone access to start a Gemini Live session."]
        )
      }
      try await connect()
      guard wantsSession, generation == audioStartGeneration else { throw CancellationError() }
      try configureAudio()
      startReceiving()
    } catch {
      guard generation == audioStartGeneration else { throw error }
      wantsSession = false
      setupComplete = false
      connectionGeneration &+= 1
      receiveTask?.cancel()
      receiveTask = nil
      stopOutgoingWorker()
      socket?.cancel(with: .goingAway, reason: nil)
      socket = nil
      stopAudio()
      throw error
    }
  }

  func stop() async {
    wantsSession = false
    audioStartGeneration &+= 1
    reconnectTask?.cancel()
    reconnectTask = nil
    receiveTask?.cancel()
    receiveTask = nil
    setupComplete = false
    connectionGeneration &+= 1
    stopOutgoingWorker()
    socket?.cancel(with: .normalClosure, reason: nil)
    socket = nil
    stopAudio()
    onReconnecting?(false)
  }

  func sendVideoFrame(_ pixelBuffer: CVPixelBuffer, orientation: CGImagePropertyOrientation = .up) {
    guard isConnected, wantsSession else { return }
    let now = ProcessInfo.processInfo.systemUptime
    guard now - lastVideoFrameAt >= 1 else { return }
    lastVideoFrameAt = now

    let image = CIImage(cvPixelBuffer: pixelBuffer).oriented(orientation)
    guard let cgImage = ciContext.createCGImage(image, from: image.extent),
          let jpeg = UIImage(cgImage: cgImage).jpegData(compressionQuality: 0.62) else {
      NSLog("[Gemini] could not encode a camera frame")
      return
    }
    sendRealtimeInput(["video": [
      "data": jpeg.base64EncodedString(),
      "mimeType": "image/jpeg",
    ]])
  }

  private func connect() async throws {
    let apiKey = GeminiConfig.apiKey
    guard !apiKey.isEmpty, let endpoint,
          var components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false) else {
      throw URLError(.badURL)
    }
    components.queryItems = [URLQueryItem(name: "key", value: apiKey)]
    guard let url = components.url else { throw URLError(.badURL) }

    connectionGeneration &+= 1
    let generation = connectionGeneration
    let task = URLSession.shared.webSocketTask(with: url)
    socket?.cancel(with: .goingAway, reason: nil)
    socket = task
    setupComplete = false
    task.resume()
    let firstMessage: URLSessionWebSocketTask.Message
    do {
      try await task.send(.string(try setupMessage()))
      firstMessage = try await task.receive()
    } catch {
      throw NSError(
        domain: "GeminiLiveSession",
        code: 6,
        userInfo: [NSLocalizedDescriptionKey: "Gemini Live connection failed: \(safeErrorDescription(error.localizedDescription))"]
      )
    }

    let data: Data
    switch firstMessage {
    case .string(let text):
      data = Data(text.utf8)
    case .data(let payload):
      data = payload
    @unknown default:
      throw NSError(domain: "GeminiLiveSession", code: 2,
                    userInfo: [NSLocalizedDescriptionKey: "Gemini returned an unsupported setup response."])
    }
    guard let response = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
      throw NSError(domain: "GeminiLiveSession", code: 2,
                    userInfo: [NSLocalizedDescriptionKey: "Gemini returned an invalid setup response."])
    }
    if let serverError = response["error"] as? [String: Any] {
      let message = serverError["message"] as? String ?? "Unknown server error."
      let code = serverError["code"] as? Int
      let status = serverError["status"] as? String
      let details = [code.map { "code \($0)" }, status].compactMap { $0 }.joined(separator: ", ")
      let prefix = details.isEmpty ? "Gemini Live API error" : "Gemini Live API error (\(details))"
      throw NSError(domain: "GeminiLiveSession", code: code ?? 2,
                    userInfo: [NSLocalizedDescriptionKey: "\(prefix): \(safeErrorDescription(message))"])
    }
    guard response["setupComplete"] is [String: Any] else {
      throw NSError(domain: "GeminiLiveSession", code: 2,
                    userInfo: [NSLocalizedDescriptionKey: "Gemini returned a setup response without setupComplete."])
    }
    guard generation == connectionGeneration, wantsSession else { throw CancellationError() }
    setupComplete = true
    startOutgoingWorker(for: task)
  }

  private func startOutgoingWorker(for task: URLSessionWebSocketTask) {
    stopOutgoingWorker()
    let (stream, continuation) = AsyncStream<OutgoingMessage>.makeStream(
      bufferingPolicy: .bufferingOldest(8)
    )
    sendQueueContinuation = continuation
    sendQueueTask = Task { [weak self] in
      for await message in stream {
        guard let self, self.wantsSession, self.socket === task,
              self.isConnected, !Task.isCancelled else { continue }
        do {
          try await task.send(.string(message.payload))
          if message.isAudio {
            self.audioDiagnostics.sentPackets += 1
            self.publishAudioDiagnostics()
          }
        } catch {
          self.reportAudioError("WebSocket audio send failed: \(self.safeErrorDescription(error.localizedDescription))")
        }
      }
    }
  }

  private func stopOutgoingWorker() {
    sendQueueContinuation?.finish()
    sendQueueContinuation = nil
    sendQueueTask?.cancel()
    sendQueueTask = nil
  }

  private func safeErrorDescription(_ description: String) -> String {
    let apiKey = GeminiConfig.apiKey
    guard !apiKey.isEmpty else { return description }
    return description.replacingOccurrences(of: apiKey, with: "[REDACTED]")
  }

  private func setupMessage() throws -> String {
    var instructions = """
    You are VisionClaw, a concise real-time voice assistant. Speak naturally in Turkish unless the user clearly speaks another language. Use the latest camera image as visual context.
    """
    if SettingsManager.shared.assistiveMode {
      instructions += " Give speech-first answers with clear spatial directions and read visible text accurately."
    }
    let setup: [String: Any] = [
      "setup": [
        "model": "models/\(model)",
        "generationConfig": ["responseModalities": ["AUDIO"]],
        "realtimeInputConfig": ["automaticActivityDetection": ["disabled": false]],
        "systemInstruction": ["parts": [["text": instructions]]],
        "inputAudioTranscription": [:],
        "outputAudioTranscription": [:],
      ],
    ]
    let data = try JSONSerialization.data(withJSONObject: setup)
    guard let string = String(data: data, encoding: .utf8) else {
      throw GeminiLiveSessionError.invalidUTF8Payload
    }
    return string
  }

  private func startReceiving() {
    guard let socket else { return }
    receiveTask = Task { [weak self] in
      guard let self else { return }
      await self.receiveMessages(from: socket)
    }
  }

  private func receiveMessages(from task: URLSessionWebSocketTask) async {
    while wantsSession, !Task.isCancelled {
      do {
        let message = try await task.receive()
        guard wantsSession, !Task.isCancelled, socket === task else { return }
        let data: Data
        switch message {
        case .string(let text):
          data = Data(text.utf8)
        case .data(let payload):
          data = payload
        @unknown default:
          continue
        }
        try handleServerMessage(data)
      } catch {
        guard wantsSession, !Task.isCancelled, socket === task else { return }
        setupComplete = false
        connectionGeneration &+= 1
        stopOutgoingWorker()
        if socket === task { socket = nil }
        task.cancel(with: .goingAway, reason: nil)
        reportAudioError("Gemini WebSocket receive failed: \(safeErrorDescription(error.localizedDescription))")
        await reconnect()
        return
      }
    }
  }

  private func handleServerMessage(_ data: Data) throws {
    guard let message = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
      throw NSError(domain: "GeminiLiveSession", code: 3)
    }
    guard let content = message["serverContent"] as? [String: Any] else { return }

    if let input = content["inputTranscription"] as? [String: Any],
       let text = input["text"] as? String {
      onCaption?(text, false)
      if Self.matchesStopCommand(text) {
        onCommandToStop?()
      }
    }
    if let output = content["outputTranscription"] as? [String: Any],
       let text = output["text"] as? String {
      onCaption?(text, true)
    }
    guard let parts = (content["modelTurn"] as? [String: Any])?["parts"] as? [[String: Any]] else {
      return
    }
    for part in parts {
      guard let inline = part["inlineData"] as? [String: Any],
        let encoded = inline["data"] as? String,
        let audio = Data(base64Encoded: encoded) else { continue }
      let mimeType = inline["mimeType"] as? String ?? "audio/pcm;rate=24000"
      guard mimeType.hasPrefix("audio/pcm"),
        let sampleRate = Self.audioSampleRate(from: mimeType),
        play(audio, sampleRate: sampleRate) else { continue }
      audioDiagnostics.receivedPackets += 1
      publishAudioDiagnostics()
    }
  }

  static func matchesStopCommand(_ text: String) -> Bool {
    let normalized = text.folding(
      options: [.diacriticInsensitive, .caseInsensitive],
      locale: Locale(identifier: "tr_TR")
    )
    return normalized.split(whereSeparator: { !$0.isLetter }).contains("kapan")
  }

  private func configureAudio() throws {
    let audioSession = AVAudioSession.sharedInstance()
    try audioSession.setCategory(.playAndRecord, mode: .voiceChat, options: [.allowBluetooth, .allowBluetoothA2DP])
    try audioSession.setActive(true)
    hasActiveAudioSession = true
    do {
      try audioSession.setPreferredIOBufferDuration(0.02)
    } catch {
      NSLog("[Gemini] could not set low-latency audio buffer: %@", error.localizedDescription)
    }
    if let glassesMic = audioSession.availableInputs?.first(where: { $0.portType == .bluetoothHFP }) {
      try audioSession.setPreferredInput(glassesMic)
    } else {
      try audioSession.overrideOutputAudioPort(.speaker)
    }

    let input = audioEngine.inputNode
    do {
      try input.setVoiceProcessingEnabled(true)
    } catch {
      NSLog("[Gemini] echo cancellation unavailable: %@", error.localizedDescription)
    }
    let inputFormat = input.outputFormat(forBus: 0)
    guard !inputTapInstalled,
          MicrophoneCaptureCoordinator.owns(microphoneClaimID),
          MicrophoneCaptureCoordinator.isValidInputFormat(inputFormat),
          let pcmFormat = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: 16_000,
            channels: 1,
            interleaved: false),
          MicrophoneCaptureCoordinator.isValidInputFormat(pcmFormat),
          let converter = AVAudioConverter(from: inputFormat, to: pcmFormat) else {
      throw NSError(domain: "GeminiLiveSession", code: 4,
                    userInfo: [NSLocalizedDescriptionKey: "Microphone audio format is unavailable."])
    }
    audioEngine.attach(player)
    playerAttached = true
    audioEngine.connect(player, to: audioEngine.mainMixerNode, format: nil)
    let (captureStream, captureContinuation) = AsyncStream<AudioCaptureEvent>.makeStream(
      bufferingPolicy: .bufferingOldest(8)
    )
    audioCaptureContinuation = captureContinuation
    audioCaptureTask = Task { [weak self] in
      for await event in captureStream {
        guard let self, self.wantsSession else { continue }
        switch event {
        case .audio(let audio):
          self.sendAudio(audio)
        case .failure(let message):
          self.reportAudioError("Microphone conversion failed: \(message)")
        }
      }
    }
    let dropReporter = audioDropReporter
    input.installTap(onBus: 0, bufferSize: 1024, format: inputFormat) { [weak self] buffer, _ in
      switch Self.convert(buffer, using: converter, format: pcmFormat) {
      case .success(let audio):
        if case .dropped = captureContinuation.yield(.audio(audio)),
           dropReporter.recordDrop() {
          Task { @MainActor [weak self] in
            guard let self else { return }
            self.audioDiagnostics.droppedPackets += self.audioDropReporter.takePendingCount()
            self.reportAudioError("Microphone processing queue is full; audio frames are being dropped.")
          }
        }
      case .failure(let error):
        _ = captureContinuation.yield(.failure(error.localizedDescription))
      }
    }
    inputTapInstalled = true
    audioEngine.prepare()
    try audioEngine.start()
    player.play()
    observeAudioConfigurationChanges()
  }

  nonisolated static func convert(
    _ input: AVAudioPCMBuffer,
    using converter: AVAudioConverter,
    format: AVAudioFormat
  ) -> Result<Data, AudioConversionError> {
    guard input.frameLength > 0,
          input.format.sampleRate.isFinite, input.format.sampleRate > 0,
          format.sampleRate.isFinite, format.sampleRate > 0 else {
      return .failure(AudioConversionError(message: "Invalid microphone buffer format or frame count."))
    }
    let requiredCapacity = Double(input.frameLength) * format.sampleRate / input.format.sampleRate + 1
    guard requiredCapacity.isFinite, requiredCapacity > 0,
          requiredCapacity <= Double(AVAudioFrameCount.max) else {
      return .failure(AudioConversionError(message: "Microphone buffer exceeds the supported frame capacity."))
    }
    let capacity = AVAudioFrameCount(requiredCapacity)
    guard let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else {
      return .failure(AudioConversionError(message: "Could not allocate the converted microphone buffer."))
    }
    var consumed = false
    var conversionError: NSError?
    let status = converter.convert(to: output, error: &conversionError) { _, inputStatus in
      guard !consumed else {
        inputStatus.pointee = .noDataNow
        return nil
      }
      consumed = true
      inputStatus.pointee = .haveData
      return input
    }
      guard status != .error, output.frameLength > 0,
          output.frameLength <= output.frameCapacity,
          let samples = output.int16ChannelData else {
        return .failure(AudioConversionError(
          message: conversionError?.localizedDescription ?? "Audio converter produced no valid PCM frames."
        ))
    }
      let byteCount = Int(output.frameLength) * MemoryLayout<Int16>.size
      return .success(Data(bytes: samples[0], count: byteCount))
  }

  private func sendAudio(_ audio: Data) {
    let now = ProcessInfo.processInfo.systemUptime
    if now - lastMicrophoneLevelUpdateAt >= 0.1 {
      lastMicrophoneLevelUpdateAt = now
      audioDiagnostics.microphoneLevel = Self.rmsLevel(audio)
      publishAudioDiagnostics()
    }
    sendRealtimeInput(["audio": [
      "data": audio.base64EncodedString(),
      "mimeType": "audio/pcm;rate=16000",
    ]])
  }

  private func sendRealtimeInput(_ input: [String: Any]) {
    guard isConnected, wantsSession else { return }
    do {
      let message = try JSONSerialization.data(withJSONObject: ["realtimeInput": input])
      guard let string = String(data: message, encoding: .utf8) else {
        throw GeminiLiveSessionError.invalidUTF8Payload
      }
      let isAudioPacket = input["audio"] != nil
      guard let sendQueueContinuation else { return }
      switch sendQueueContinuation.yield(OutgoingMessage(payload: string, isAudio: isAudioPacket)) {
      case .enqueued:
        break
      case .dropped(let dropped):
        if dropped.isAudio {
          audioDiagnostics.droppedPackets += 1
          reportAudioError("Audio send queue is full; microphone packets are being dropped.")
        }
      case .terminated:
        reportAudioError("Audio send queue is closed.")
      @unknown default:
        reportAudioError("Audio send queue returned an unknown state.")
      }
    } catch {
      reportAudioError("Could not encode realtime input: \(error.localizedDescription)")
    }
  }

  private func play(_ data: Data, sampleRate: Double) -> Bool {
    guard wantsSession, setupComplete, audioEngine.isRunning, player.isPlaying,
          MicrophoneCaptureCoordinator.owns(microphoneClaimID),
          let outputFormat = playerOutputFormat() else {
      reportAudioError("Gemini playback is unavailable because its audio engine or player connection is inactive.")
      return false
    }

    switch Self.convertPlaybackAudio(data, sampleRate: sampleRate, to: outputFormat) {
    case .failure(let error):
      reportAudioError("Gemini playback audio was dropped: \(error.localizedDescription)")
      return false
    case .success(let buffer):
      guard buffer.frameLength > 0,
            buffer.frameLength <= buffer.frameCapacity,
            Self.audioFormatsMatch(buffer.format, outputFormat) else {
        reportAudioError("Gemini playback conversion produced an incompatible audio buffer.")
        return false
      }
      player.scheduleBuffer(buffer)
      return true
    }
  }

  nonisolated static func convertPlaybackAudio(
    _ data: Data,
    sampleRate: Double,
    to outputFormat: AVAudioFormat
  ) -> Result<AVAudioPCMBuffer, AudioConversionError> {
    guard sampleRate.isFinite, sampleRate > 0,
          outputFormat.sampleRate.isFinite, outputFormat.sampleRate > 0,
          outputFormat.channelCount > 0,
          outputFormat.commonFormat != .otherFormat,
          !data.isEmpty, data.count.isMultiple(of: MemoryLayout<Int16>.size) else {
      return .failure(AudioConversionError(message: "Invalid Gemini PCM data or playback format."))
    }
    guard let inputFormat = AVAudioFormat(
      commonFormat: .pcmFormatInt16,
      sampleRate: sampleRate,
      channels: 1,
      interleaved: false),
      let converter = AVAudioConverter(from: inputFormat, to: outputFormat) else {
      return .failure(AudioConversionError(message: "Could not create the Gemini playback audio converter."))
    }
    let frameCount = data.count / MemoryLayout<Int16>.size
    guard frameCount > 0, frameCount <= Int(AVAudioFrameCount.max) else {
      return .failure(AudioConversionError(message: "Gemini PCM packet exceeds the supported frame capacity."))
    }
    guard let input = AVAudioPCMBuffer(
      pcmFormat: inputFormat,
      frameCapacity: AVAudioFrameCount(frameCount)),
      let samples = input.int16ChannelData?[0] else {
      return .failure(AudioConversionError(message: "Could not allocate the Gemini PCM input buffer."))
    }
    input.frameLength = AVAudioFrameCount(frameCount)
    data.withUnsafeBytes { bytes in
      if let baseAddress = bytes.baseAddress {
        memcpy(samples, baseAddress, data.count)
      }
    }

    let requiredCapacity = Double(frameCount) * outputFormat.sampleRate / sampleRate + 32
    guard requiredCapacity.isFinite, requiredCapacity > 0,
          requiredCapacity <= Double(AVAudioFrameCount.max),
          let output = AVAudioPCMBuffer(
            pcmFormat: outputFormat,
            frameCapacity: AVAudioFrameCount(requiredCapacity)) else {
      return .failure(AudioConversionError(message: "Could not allocate the Gemini playback output buffer."))
    }
    var consumed = false
    var conversionError: NSError?
    let status = converter.convert(to: output, error: &conversionError) { _, inputStatus in
      guard !consumed else {
        inputStatus.pointee = .noDataNow
        return nil
      }
      consumed = true
      inputStatus.pointee = .haveData
      return input
    }
    guard status != .error, output.frameLength > 0,
          output.frameLength <= output.frameCapacity else {
      return .failure(AudioConversionError(
        message: conversionError?.localizedDescription ?? "Gemini playback conversion produced no valid PCM frames."
      ))
    }
    return .success(output)
  }

  private func playerOutputFormat() -> AVAudioFormat? {
    let mixer = audioEngine.mainMixerNode
    guard playerAttached,
          audioEngine.attachedNodes.contains(where: { $0 === player }),
          audioEngine.outputConnectionPoints(for: player, outputBus: 0).contains(where: {
            $0.node === mixer && $0.bus == 0
          }) else {
      return nil
    }
    let playerFormat = player.outputFormat(forBus: 0)
    let mixerInputFormat = mixer.inputFormat(forBus: 0)
    guard Self.audioFormatsMatch(playerFormat, mixerInputFormat) else { return nil }
    return playerFormat
  }

  nonisolated private static func audioFormatsMatch(_ lhs: AVAudioFormat, _ rhs: AVAudioFormat) -> Bool {
    lhs.sampleRate.isFinite && lhs.sampleRate > 0
      && lhs.channelCount > 0
      && lhs.sampleRate == rhs.sampleRate
      && lhs.channelCount == rhs.channelCount
      && lhs.commonFormat == rhs.commonFormat
      && lhs.isInterleaved == rhs.isInterleaved
  }

  private func observeAudioConfigurationChanges() {
    removeAudioConfigurationObservers()
    let generation = audioStartGeneration
    audioEngineConfigurationObserver = NotificationCenter.default.addObserver(
      forName: .AVAudioEngineConfigurationChange,
      object: audioEngine,
      queue: .main
    ) { [weak self] _ in
      Task { @MainActor [weak self] in
        self?.refreshPlaybackConnection(for: generation)
      }
    }
    audioRouteChangeObserver = NotificationCenter.default.addObserver(
      forName: AVAudioSession.routeChangeNotification,
      object: AVAudioSession.sharedInstance(),
      queue: .main
    ) { [weak self] _ in
      Task { @MainActor [weak self] in
        self?.refreshPlaybackConnection(for: generation)
      }
    }
  }

  private func refreshPlaybackConnection(for generation: Int) {
    guard generation == audioStartGeneration, wantsSession, playerAttached else { return }
    player.stop()
    audioEngine.stop()
    audioEngine.disconnectNodeOutput(player)
    audioEngine.connect(player, to: audioEngine.mainMixerNode, format: nil)
    audioEngine.prepare()
    do {
      try audioEngine.start()
      player.play()
    } catch {
      reportAudioError("Could not restart Gemini playback after an audio route change: \(error.localizedDescription)")
    }
  }

  private func removeAudioConfigurationObservers() {
    if let audioEngineConfigurationObserver {
      NotificationCenter.default.removeObserver(audioEngineConfigurationObserver)
      self.audioEngineConfigurationObserver = nil
    }
    if let audioRouteChangeObserver {
      NotificationCenter.default.removeObserver(audioRouteChangeObserver)
      self.audioRouteChangeObserver = nil
    }
  }

  nonisolated private static func audioSampleRate(from mimeType: String) -> Double? {
    guard let rate = mimeType.split(separator: ";").first(where: { $0.hasPrefix("rate=") }),
          let sampleRate = Double(rate.dropFirst("rate=".count)), sampleRate > 0 else {
      return 24_000
    }
    return sampleRate
  }

  nonisolated private static func rmsLevel(_ audio: Data) -> Float {
    audio.withUnsafeBytes { bytes in
      let samples = bytes.bindMemory(to: Int16.self)
      guard !samples.isEmpty else { return 0 }
      let squaredSum = samples.reduce(0.0) { total, sample in
        let normalized = Double(sample) / Double(Int16.max)
        return total + normalized * normalized
      }
      return Float(min(1, sqrt(squaredSum / Double(samples.count))))
    }
  }

  private func publishAudioDiagnostics(force: Bool = false) {
    let now = ProcessInfo.processInfo.systemUptime
    guard force || now - lastDiagnosticsUpdateAt >= 0.2 else { return }
    lastDiagnosticsUpdateAt = now
    onAudioDiagnostics?(audioDiagnostics)
  }

  private func reportAudioError(_ message: String) {
    guard audioDiagnostics.lastError != message else {
      publishAudioDiagnostics()
      return
    }
    audioDiagnostics.lastError = message
    publishAudioDiagnostics(force: true)
    NSLog("[Gemini] %@", message)
  }

  private func reconnect() async {
    guard wantsSession, reconnectTask == nil else { return }
    onReconnecting?(true)
    reconnectTask = Task { [weak self] in
      guard let self else { return }
      var delay: UInt64 = 1
      while self.wantsSession, !Task.isCancelled {
        do {
          try await Task.sleep(nanoseconds: delay * 1_000_000_000)
          try await self.connect()
          self.onReconnecting?(false)
          self.reconnectTask = nil
          self.startReceiving()
          return
        } catch {
          NSLog("[Gemini] reconnect failed: %@", self.safeErrorDescription(error.localizedDescription))
          delay = min(delay * 2, 30)
        }
      }
      self.reconnectTask = nil
    }
    await reconnectTask?.value
  }

  private func stopAudio() {
    removeAudioConfigurationObservers()
    if inputTapInstalled {
      audioEngine.inputNode.removeTap(onBus: 0)
      inputTapInstalled = false
    }
    audioCaptureContinuation?.finish()
    audioCaptureContinuation = nil
    audioCaptureTask?.cancel()
    audioCaptureTask = nil
    player.stop()
    audioEngine.stop()
    if playerAttached {
      audioEngine.disconnectNodeOutput(player)
      audioEngine.detach(player)
      playerAttached = false
    }
    if hasActiveAudioSession {
      hasActiveAudioSession = false
      do {
        try AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
      } catch {
        NSLog("[Gemini] audio session deactivation failed: %@", error.localizedDescription)
      }
    }
    MicrophoneCaptureCoordinator.release(microphoneClaimID)
  }

  private func requestMicrophonePermission() async -> Bool {
    let session = AVAudioSession.sharedInstance()
    switch session.recordPermission {
    case .granted:
      return true
    case .denied:
      return false
    case .undetermined:
      return await withCheckedContinuation { continuation in
        session.requestRecordPermission { continuation.resume(returning: $0) }
      }
    @unknown default:
      return false
    }
  }
}
