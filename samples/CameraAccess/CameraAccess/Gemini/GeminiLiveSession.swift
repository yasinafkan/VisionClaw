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

@MainActor
final class GeminiLiveSession {
  struct AudioDiagnostics: Equatable {
    var microphoneLevel: Float = 0
    var sentPackets = 0
    var receivedPackets = 0
  }

  var onCaption: ((String, Bool) -> Void)?
  var onCommandToStop: (() -> Void)?
  var onReconnecting: ((Bool) -> Void)?
  var onAudioDiagnostics: ((AudioDiagnostics) -> Void)?

  private let endpoint = URL(string:
    "wss://generativelanguage.googleapis.com/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent")!
  private let model = "gemini-4-live"
  private let audioEngine = AVAudioEngine()
  private let player = AVAudioPlayerNode()
  private let ciContext = CIContext()
  private var socket: URLSessionWebSocketTask?
  private var receiveTask: Task<Void, Never>?
  private var reconnectTask: Task<Void, Never>?
  private var sendTask: Task<Void, Never>?
  private var inputTapInstalled = false
  private var playerAttached = false
  private var wantsSession = false
  private var setupComplete = false
  private var connectionGeneration = 0
  private var lastVideoFrameAt: TimeInterval = 0
  private var lastMicrophoneLevelUpdateAt: TimeInterval = 0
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

    wantsSession = true
    audioDiagnostics = AudioDiagnostics()
    onAudioDiagnostics?(audioDiagnostics)
    guard await requestMicrophonePermission(), wantsSession else {
      wantsSession = false
      throw NSError(
        domain: "GeminiLiveSession",
        code: 5,
        userInfo: [NSLocalizedDescriptionKey: "Allow microphone access to start a Gemini Live session."]
      )
    }

    do {
      try await connect()
      try configureAudio()
      startReceiving()
    } catch {
      wantsSession = false
      setupComplete = false
      connectionGeneration &+= 1
      receiveTask?.cancel()
      receiveTask = nil
      socket?.cancel(with: .goingAway, reason: nil)
      socket = nil
      stopAudio()
      throw error
    }
  }

  func stop() async {
    wantsSession = false
    reconnectTask?.cancel()
    reconnectTask = nil
    receiveTask?.cancel()
    receiveTask = nil
    setupComplete = false
    connectionGeneration &+= 1
    sendTask?.cancel()
    sendTask = nil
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
    guard !apiKey.isEmpty,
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
        sendTask?.cancel()
        sendTask = nil
        if socket === task { socket = nil }
        task.cancel(with: .goingAway, reason: nil)
        NSLog("[Gemini] WebSocket disconnected: %@", safeErrorDescription(error.localizedDescription))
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
      let normalized = text.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "tr_TR"))
      if normalized.split(whereSeparator: { !$0.isLetter }).contains("kapan") {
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
      onAudioDiagnostics?(audioDiagnostics)
    }
  }

  private func configureAudio() throws {
    let audioSession = AVAudioSession.sharedInstance()
    try audioSession.setCategory(.playAndRecord, mode: .voiceChat, options: [.allowBluetooth, .allowBluetoothA2DP])
    try audioSession.setActive(true)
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
    guard inputFormat.sampleRate > 0,
          let pcmFormat = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: 16_000,
            channels: 1,
            interleaved: false),
          let converter = AVAudioConverter(from: inputFormat, to: pcmFormat) else {
      throw NSError(domain: "GeminiLiveSession", code: 4,
                    userInfo: [NSLocalizedDescriptionKey: "Microphone audio format is unavailable."])
    }
    audioEngine.attach(player)
    playerAttached = true
    audioEngine.connect(player, to: audioEngine.mainMixerNode, format: nil)
    input.installTap(onBus: 0, bufferSize: 1024, format: inputFormat) { [weak self] buffer, _ in
      guard let self, let converted = Self.convert(buffer, using: converter, format: pcmFormat) else { return }
      Task { @MainActor [weak self] in self?.sendAudio(converted) }
    }
    inputTapInstalled = true
    audioEngine.prepare()
    try audioEngine.start()
    player.play()
  }

  nonisolated private static func convert(
    _ input: AVAudioPCMBuffer,
    using converter: AVAudioConverter,
    format: AVAudioFormat
  ) -> Data? {
    let capacity = AVAudioFrameCount(Double(input.frameLength) * format.sampleRate / input.format.sampleRate + 1)
    guard let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return nil }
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
          let samples = output.int16ChannelData else {
      if let conversionError {
        NSLog("[Gemini] microphone conversion failed: %@", conversionError.localizedDescription)
      }
      return nil
    }
    return Data(bytes: samples[0], count: Int(output.frameLength) * MemoryLayout<Int16>.size)
  }

  private func sendAudio(_ audio: Data) {
    let now = ProcessInfo.processInfo.systemUptime
    if now - lastMicrophoneLevelUpdateAt >= 0.1 {
      lastMicrophoneLevelUpdateAt = now
      audioDiagnostics.microphoneLevel = Self.rmsLevel(audio)
      onAudioDiagnostics?(audioDiagnostics)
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
      let previousSend = sendTask
      let generation = connectionGeneration
      let isAudioPacket = input["audio"] != nil
      sendTask = Task { [weak self] in
        await previousSend?.value
        guard let self, self.connectionGeneration == generation,
              self.isConnected, let socket = self.socket else { return }
        do {
          try await socket.send(.string(string))
          if isAudioPacket {
            self.audioDiagnostics.sentPackets += 1
            self.onAudioDiagnostics?(self.audioDiagnostics)
          }
        } catch {
          NSLog("[Gemini] realtime input send failed: %@", self.safeErrorDescription(error.localizedDescription))
        }
      }
    } catch {
      NSLog("[Gemini] could not encode realtime input: %@", error.localizedDescription)
    }
  }

  private func play(_ data: Data, sampleRate: Double) -> Bool {
    guard let format = AVAudioFormat(
      commonFormat: .pcmFormatInt16,
      sampleRate: sampleRate,
      channels: 1,
      interleaved: false),
      data.count >= MemoryLayout<Int16>.size,
      data.count.isMultiple(of: MemoryLayout<Int16>.size) else { return false }
    let frameCount = data.count / MemoryLayout<Int16>.size
    guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frameCount)),
          let samples = buffer.int16ChannelData?[0] else { return false }
    buffer.frameLength = AVAudioFrameCount(frameCount)
    data.withUnsafeBytes { bytes in
      if let baseAddress = bytes.baseAddress {
        memcpy(samples, baseAddress, data.count)
      }
    }
    player.scheduleBuffer(buffer)
    return true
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
    if inputTapInstalled {
      audioEngine.inputNode.removeTap(onBus: 0)
      inputTapInstalled = false
    }
    player.stop()
    audioEngine.stop()
    if playerAttached {
      audioEngine.disconnectNodeOutput(player)
      audioEngine.detach(player)
      playerAttached = false
    }
    do {
      try AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    } catch {
      NSLog("[Gemini] audio session deactivation failed: %@", error.localizedDescription)
    }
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
