import AVFoundation
import Foundation
import Speech

struct WakeWordDiagnostics: Equatable {
  var isListening = false
  var microphoneLevel: Float = 0
  var lastRecognizedWords = "—"
  var microphonePermission = "Bilinmiyor"
  var speechRecognitionPermission = "Bilinmiyor"
  var supportsOnDeviceRecognition: Bool?
  var ownsMicrophone = false
  var error: String?
}

private final class WakeWordMeterThrottle: @unchecked Sendable {
  private let lock = NSLock()
  private var lastReportAt: TimeInterval = 0

  func shouldReport(at time: TimeInterval) -> Bool {
    lock.lock()
    defer { lock.unlock() }
    guard time - lastReportAt >= 0.2 else { return false }
    lastReportAt = time
    return true
  }
}

@MainActor
enum MicrophoneCaptureCoordinator {
  private static var activeOwner: UUID?

  static func claim(_ owner: UUID) -> Bool {
    guard activeOwner == nil || activeOwner == owner else { return false }
    activeOwner = owner
    return true
  }

  static func release(_ owner: UUID) {
    guard activeOwner == owner else { return }
    activeOwner = nil
  }

  static func owns(_ owner: UUID) -> Bool {
    activeOwner == owner
  }

  static func isValidInputFormat(
    sampleRate: Double,
    channelCount: UInt32,
    commonFormat: AVAudioCommonFormat
  ) -> Bool {
    sampleRate.isFinite && sampleRate > 0 && channelCount > 0 && commonFormat != .otherFormat
  }

  static func isValidInputFormat(_ format: AVAudioFormat) -> Bool {
    isValidInputFormat(
      sampleRate: format.sampleRate,
      channelCount: format.channelCount,
      commonFormat: format.commonFormat
    )
  }
}

@MainActor
final class WakeWordListener {
  private let microphoneClaimID = UUID()
  private let audioEngine = AVAudioEngine()
  private let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "tr-TR"))
  private var request: SFSpeechAudioBufferRecognitionRequest?
  private var recognitionTask: SFSpeechRecognitionTask?
  private var onWake: (() -> Void)?
  private var isStarting = false
  private var startGeneration = 0
  private var tapInstalled = false
  private var restartingRecognition = false
  private var hasActiveAudioSession = false
  private(set) var isListening = false
  private(set) var diagnostics = WakeWordDiagnostics()
  var onDiagnostics: ((WakeWordDiagnostics) -> Void)?
  private let meterThrottle = WakeWordMeterThrottle()

  init() {
    diagnostics.microphonePermission = Self.microphonePermissionDescription(
      AVAudioSession.sharedInstance().recordPermission
    )
    diagnostics.speechRecognitionPermission = Self.speechPermissionDescription(
      SFSpeechRecognizer.authorizationStatus()
    )
    diagnostics.supportsOnDeviceRecognition = recognizer?.supportsOnDeviceRecognition
  }

  func start(onWake: @escaping () -> Void) {
    guard !isListening, !isStarting else { return }
    guard MicrophoneCaptureCoordinator.claim(microphoneClaimID) else {
      updateDiagnostics {
        $0.ownsMicrophone = false
        $0.error = "Mikrofon başka bir ses oturumu tarafından kullanılıyor."
      }
      return
    }
    updateDiagnostics {
      $0.ownsMicrophone = true
      $0.microphonePermission = Self.microphonePermissionDescription(
        AVAudioSession.sharedInstance().recordPermission
      )
      $0.speechRecognitionPermission = Self.speechPermissionDescription(
        SFSpeechRecognizer.authorizationStatus()
      )
      $0.supportsOnDeviceRecognition = recognizer?.supportsOnDeviceRecognition
      $0.error = nil
    }
    guard let recognizer, recognizer.supportsOnDeviceRecognition else {
      MicrophoneCaptureCoordinator.release(microphoneClaimID)
      updateDiagnostics {
        $0.ownsMicrophone = false
        $0.error = "Türkçe cihaz üstü Speech Recognition kullanılamıyor."
      }
      return
    }
    isStarting = true
    startGeneration &+= 1
    let generation = startGeneration
    self.onWake = onWake
    SFSpeechRecognizer.requestAuthorization { [weak self] authorization in
      Task { @MainActor [weak self] in
        guard let self else { return }
        guard self.isStarting, self.startGeneration == generation else { return }
        self.updateDiagnostics {
          $0.speechRecognitionPermission = Self.speechPermissionDescription(authorization)
        }
        guard authorization == .authorized else {
          self.isStarting = false
          MicrophoneCaptureCoordinator.release(self.microphoneClaimID)
          self.updateDiagnostics {
            $0.ownsMicrophone = false
            $0.error = "Speech Recognition izni verilmedi. Ayarlar'dan izin verin."
          }
          return
        }
        await self.startAfterPermissions(generation: generation)
      }
    }
  }

  func stop(deactivateAudioSession: Bool = true) {
    isStarting = false
    startGeneration &+= 1
    isListening = false
    MicrophoneCaptureCoordinator.release(microphoneClaimID)
    updateDiagnostics {
      $0.isListening = false
      $0.ownsMicrophone = false
      $0.microphoneLevel = 0
    }
    if tapInstalled {
      audioEngine.inputNode.removeTap(onBus: 0)
      tapInstalled = false
    }
    request?.endAudio()
    request = nil
    recognitionTask?.cancel()
    recognitionTask = nil
    onWake = nil
    if audioEngine.isRunning { audioEngine.stop() }
    if hasActiveAudioSession {
      hasActiveAudioSession = false
      if deactivateAudioSession {
        do {
          try AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        } catch {
          NSLog("[WakeWord] audio session deactivation failed: %@", error.localizedDescription)
        }
      }
    }
  }

  private func startAfterPermissions(generation: Int) async {
    guard isStarting, startGeneration == generation else { return }
    let audioSession = AVAudioSession.sharedInstance()
    updateDiagnostics {
      $0.microphonePermission = Self.microphonePermissionDescription(audioSession.recordPermission)
    }
    if audioSession.recordPermission != .granted {
      let granted = await withCheckedContinuation { continuation in
        audioSession.requestRecordPermission { continuation.resume(returning: $0) }
      }
      guard granted, isStarting, startGeneration == generation else {
        guard startGeneration == generation else { return }
        isStarting = false
        MicrophoneCaptureCoordinator.release(microphoneClaimID)
        updateDiagnostics {
          $0.ownsMicrophone = false
          $0.microphonePermission = Self.microphonePermissionDescription(audioSession.recordPermission)
          if !granted { $0.error = "Mikrofon izni verilmedi. Ayarlar'dan izin verin." }
        }
        return
      }
    }

    do {
      try audioSession.setCategory(.record, mode: .measurement, options: [.allowBluetooth])
      do {
        try audioSession.setPreferredIOBufferDuration(0.1)
      } catch {
        NSLog("[WakeWord] could not set low-power audio buffer: %@", error.localizedDescription)
      }
      if let glassesMic = audioSession.availableInputs?.first(where: { $0.portType == .bluetoothHFP }) {
        try audioSession.setPreferredInput(glassesMic)
      }
      try audioSession.setActive(true)
      hasActiveAudioSession = true
      let input = audioEngine.inputNode
      let format = input.outputFormat(forBus: 0)
      guard MicrophoneCaptureCoordinator.owns(microphoneClaimID),
        MicrophoneCaptureCoordinator.isValidInputFormat(format) else {
        throw NSError(domain: "WakeWordListener", code: 1,
                      userInfo: [NSLocalizedDescriptionKey: "Mikrofon girişi kullanılamıyor."])
      }
      guard beginRecognition(on: input, format: format) else {
        throw NSError(domain: "WakeWordListener", code: 2,
              userInfo: [NSLocalizedDescriptionKey: "Mikrofon giriş biçimi kullanılamıyor."])
      }
      try audioEngine.start()
      isStarting = false
      isListening = true
      updateDiagnostics {
        $0.isListening = true
        $0.ownsMicrophone = MicrophoneCaptureCoordinator.owns(microphoneClaimID)
        $0.error = nil
      }
    } catch {
      isStarting = false
      isListening = false
      if tapInstalled {
        audioEngine.inputNode.removeTap(onBus: 0)
        tapInstalled = false
      }
      request?.endAudio()
      request = nil
      recognitionTask?.cancel()
      recognitionTask = nil
      if audioEngine.isRunning { audioEngine.stop() }
      if hasActiveAudioSession {
        hasActiveAudioSession = false
        do {
          try audioSession.setActive(false, options: .notifyOthersOnDeactivation)
        } catch {
          NSLog("[WakeWord] audio session cleanup failed: %@", error.localizedDescription)
        }
      }
      MicrophoneCaptureCoordinator.release(microphoneClaimID)
      updateDiagnostics {
        $0.isListening = false
        $0.ownsMicrophone = false
        $0.microphoneLevel = 0
        $0.error = error.localizedDescription
      }
      NSLog("[WakeWord] could not start local recognition: %@", error.localizedDescription)
    }
  }

  private func beginRecognition(on input: AVAudioInputNode, format: AVAudioFormat) -> Bool {
    guard (isListening || isStarting), !tapInstalled, let recognizer,
          MicrophoneCaptureCoordinator.owns(microphoneClaimID),
          MicrophoneCaptureCoordinator.isValidInputFormat(format) else { return false }
    let request = SFSpeechAudioBufferRecognitionRequest()
    request.shouldReportPartialResults = true
    request.requiresOnDeviceRecognition = true
    self.request = request
    let meterThrottle = self.meterThrottle
    input.installTap(onBus: 0, bufferSize: 4096, format: format) { [weak self] buffer, _ in
      request.append(buffer)
      guard meterThrottle.shouldReport(at: ProcessInfo.processInfo.systemUptime) else { return }
      let level = Self.normalizedLevel(for: buffer)
      Task { @MainActor [weak self] in
        guard let self, self.isListening else { return }
        self.updateDiagnostics { $0.microphoneLevel = level }
      }
    }
    tapInstalled = true
    recognitionTask = recognizer.recognitionTask(with: request) { [weak self] result, error in
      guard let result else {
        Task { @MainActor [weak self] in self?.restartAfterRecognitionEnded(error) }
        return
      }
      let text = result.bestTranscription.formattedString
      let isFinal = result.isFinal
      Task { @MainActor [weak self] in
        guard let self, self.isListening else { return }
        self.updateDiagnostics {
          $0.lastRecognizedWords = text
          $0.error = nil
        }
        if Self.matchesWakePhrase(text) {
          let callback = self.onWake
          self.stop()
          callback?()
        } else if isFinal {
          self.restartAfterRecognitionEnded(nil)
        }
      }
    }
    return true
  }

  private func restartAfterRecognitionEnded(_ error: Error?) {
    guard isListening, !restartingRecognition else { return }
    restartingRecognition = true
    if let error {
      updateDiagnostics { $0.error = error.localizedDescription }
      NSLog("[WakeWord] local recognition restarted: %@", error.localizedDescription)
    }
    if tapInstalled {
      audioEngine.inputNode.removeTap(onBus: 0)
      tapInstalled = false
    }
    request?.endAudio()
    request = nil
    recognitionTask = nil
    let input = audioEngine.inputNode
    let format = input.outputFormat(forBus: 0)
    guard beginRecognition(on: input, format: format) else {
      restartingRecognition = false
      stop()
      updateDiagnostics { $0.error = "Mikrofon biçimi değişti; dinleyici yeniden başlatılamadı." }
      NSLog("[WakeWord] microphone format became unavailable")
      return
    }
    restartingRecognition = false
  }

  static func matchesWakePhrase(_ text: String) -> Bool {
    let normalized = text
      .lowercased(with: Locale(identifier: "tr_TR"))
      .folding(options: [.diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
      .split(whereSeparator: { !$0.isLetter })
      .joined(separator: " ")
    return normalized.contains("hey gemini") || normalized.contains("hey cemini") ||
      normalized.contains("gemini ac")
  }

  private func updateDiagnostics(_ update: (inout WakeWordDiagnostics) -> Void) {
    update(&diagnostics)
    onDiagnostics?(diagnostics)
  }

  private static func microphonePermissionDescription(_ permission: AVAudioSession.RecordPermission) -> String {
    switch permission {
    case .granted: return "Verildi"
    case .denied: return "Reddedildi"
    case .undetermined: return "Sorulmadı"
    @unknown default: return "Bilinmiyor"
    }
  }

  private static func speechPermissionDescription(_ authorization: SFSpeechRecognizerAuthorizationStatus) -> String {
    switch authorization {
    case .authorized: return "Verildi"
    case .denied: return "Reddedildi"
    case .restricted: return "Kısıtlı"
    case .notDetermined: return "Sorulmadı"
    @unknown default: return "Bilinmiyor"
    }
  }

  nonisolated private static func normalizedLevel(for buffer: AVAudioPCMBuffer) -> Float {
    let frameCount = Int(buffer.frameLength)
    let channelCount = Int(buffer.format.channelCount)
    guard frameCount > 0, channelCount > 0 else { return 0 }
    let floatSamples = buffer.floatChannelData
    let int16Samples = buffer.int16ChannelData
    guard floatSamples != nil || int16Samples != nil else { return 0 }
    var sumSquares = 0.0
    for channel in 0..<channelCount {
      for frame in 0..<frameCount {
        let sample: Double
        if let floatSamples {
          sample = Double(floatSamples[channel][frame])
        } else if let int16Samples {
          sample = Double(int16Samples[channel][frame]) / Double(Int16.max)
        } else {
          return 0
        }
        sumSquares += sample * sample
      }
    }
    let rms = sqrt(sumSquares / Double(frameCount * channelCount))
    guard rms > 0 else { return 0 }
    let decibels = 20 * log10(rms)
    return Float(min(1, max(0, (decibels + 60) / 60)))
  }
}
