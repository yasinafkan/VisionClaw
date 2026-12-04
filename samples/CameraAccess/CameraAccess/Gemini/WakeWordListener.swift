import AVFoundation
import Foundation
import Speech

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

  func start(onWake: @escaping () -> Void) {
    guard !isListening, !isStarting else { return }
    guard MicrophoneCaptureCoordinator.claim(microphoneClaimID) else {
      NSLog("[WakeWord] microphone is owned by another audio session")
      return
    }
    guard let recognizer, recognizer.supportsOnDeviceRecognition else {
      MicrophoneCaptureCoordinator.release(microphoneClaimID)
      NSLog("[WakeWord] on-device Turkish speech recognition is unavailable")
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
        guard authorization == .authorized else {
          self.isStarting = false
          MicrophoneCaptureCoordinator.release(self.microphoneClaimID)
          NSLog("[WakeWord] speech recognition permission was not granted")
          return
        }
        await self.startAfterPermissions(generation: generation)
      }
    }
  }

  func stop() {
    isStarting = false
    startGeneration &+= 1
    isListening = false
    MicrophoneCaptureCoordinator.release(microphoneClaimID)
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
      do {
        try AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
      } catch {
        NSLog("[WakeWord] audio session deactivation failed: %@", error.localizedDescription)
      }
    }
  }

  private func startAfterPermissions(generation: Int) async {
    guard isStarting, startGeneration == generation else { return }
    let audioSession = AVAudioSession.sharedInstance()
    if audioSession.recordPermission != .granted {
      let granted = await withCheckedContinuation { continuation in
        audioSession.requestRecordPermission { continuation.resume(returning: $0) }
      }
      guard granted, isStarting, startGeneration == generation else {
        guard startGeneration == generation else { return }
        isStarting = false
        MicrophoneCaptureCoordinator.release(microphoneClaimID)
        if !granted { NSLog("[WakeWord] microphone permission was not granted") }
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
                      userInfo: [NSLocalizedDescriptionKey: "Microphone input is unavailable."])
      }
      isListening = true
      guard beginRecognition(on: input, format: format) else {
        throw NSError(domain: "WakeWordListener", code: 2,
              userInfo: [NSLocalizedDescriptionKey: "Microphone input format is unavailable."])
      }
      try audioEngine.start()
      isStarting = false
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
      NSLog("[WakeWord] could not start local recognition: %@", error.localizedDescription)
    }
  }

  private func beginRecognition(on input: AVAudioInputNode, format: AVAudioFormat) -> Bool {
    guard isListening, !tapInstalled, let recognizer,
          MicrophoneCaptureCoordinator.owns(microphoneClaimID),
          MicrophoneCaptureCoordinator.isValidInputFormat(format) else { return false }
    let request = SFSpeechAudioBufferRecognitionRequest()
    request.shouldReportPartialResults = true
    request.requiresOnDeviceRecognition = true
    self.request = request
    input.installTap(onBus: 0, bufferSize: 4096, format: format) { buffer, _ in
      request.append(buffer)
    }
    tapInstalled = true
    recognitionTask = recognizer.recognitionTask(with: request) { [weak self] result, error in
      guard let result else {
        if let error {
          Task { @MainActor [weak self] in self?.restartAfterRecognitionEnded(error) }
        }
        return
      }
      let text = result.bestTranscription.formattedString
      let normalized = text.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "tr_TR"))
      if normalized.contains("hey gemini") || normalized.contains("hey cemini") {
        Task { @MainActor [weak self] in
          guard let self, self.isListening else { return }
          let callback = self.onWake
          self.stop()
          callback?()
        }
      } else if result.isFinal {
        Task { @MainActor [weak self] in self?.restartAfterRecognitionEnded(nil) }
      }
    }
    return true
  }

  private func restartAfterRecognitionEnded(_ error: Error?) {
    guard isListening, !restartingRecognition else { return }
    restartingRecognition = true
    if let error {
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
      NSLog("[WakeWord] microphone format became unavailable")
      return
    }
    restartingRecognition = false
  }
}
