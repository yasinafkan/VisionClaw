import AVFoundation
import Foundation
import Speech

@MainActor
final class WakeWordListener {
  private let audioEngine = AVAudioEngine()
  private let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "tr-TR"))
  private var request: SFSpeechAudioBufferRecognitionRequest?
  private var recognitionTask: SFSpeechRecognitionTask?
  private var onWake: (() -> Void)?
  private var isStarting = false
  private var tapInstalled = false
  private var restartingRecognition = false
  private var hasActiveAudioSession = false
  private(set) var isListening = false

  func start(onWake: @escaping () -> Void) {
    guard !isListening, !isStarting else { return }
    guard let recognizer, recognizer.supportsOnDeviceRecognition else {
      NSLog("[WakeWord] on-device Turkish speech recognition is unavailable")
      return
    }
    isStarting = true
    self.onWake = onWake
    SFSpeechRecognizer.requestAuthorization { [weak self] authorization in
      Task { @MainActor [weak self] in
        guard let self else { return }
        guard self.isStarting else { return }
        guard authorization == .authorized else {
          self.isStarting = false
          NSLog("[WakeWord] speech recognition permission was not granted")
          return
        }
        await self.startAfterPermissions()
      }
    }
  }

  func stop() {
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

  private func startAfterPermissions() async {
    guard isStarting else { return }
    let audioSession = AVAudioSession.sharedInstance()
    guard audioSession.recordPermission == .granted else {
      let granted = await withCheckedContinuation { continuation in
        audioSession.requestRecordPermission { continuation.resume(returning: $0) }
      }
      guard granted, isStarting else {
        isStarting = false
        if !granted { NSLog("[WakeWord] microphone permission was not granted") }
        return
      }
    }

    do {
      try audioSession.setCategory(.record, mode: .measurement, options: [.allowBluetooth])
      if let glassesMic = audioSession.availableInputs?.first(where: { $0.portType == .bluetoothHFP }) {
        try audioSession.setPreferredInput(glassesMic)
      }
      try audioSession.setActive(true)
      hasActiveAudioSession = true
      let input = audioEngine.inputNode
      let format = input.outputFormat(forBus: 0)
      guard format.sampleRate > 0 else {
        throw NSError(domain: "WakeWordListener", code: 1,
                      userInfo: [NSLocalizedDescriptionKey: "Microphone input is unavailable."])
      }
      isListening = true
      beginRecognition(on: input, format: format)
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
      NSLog("[WakeWord] could not start local recognition: %@", error.localizedDescription)
    }
  }

  private func beginRecognition(on input: AVAudioInputNode, format: AVAudioFormat) {
    guard isListening, let recognizer else { return }
    let request = SFSpeechAudioBufferRecognitionRequest()
    request.shouldReportPartialResults = true
    request.requiresOnDeviceRecognition = true
    self.request = request
    input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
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
    beginRecognition(on: audioEngine.inputNode, format: audioEngine.inputNode.outputFormat(forBus: 0))
    restartingRecognition = false
  }
}
