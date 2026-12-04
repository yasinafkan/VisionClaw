/*
 * Copyright (c) Meta Platforms, Inc. and affiliates.
 * All rights reserved.
 *
 * This source code is licensed under the license found in the
 * LICENSE file in the root directory of this source tree.
 */

import AVFoundation
import Foundation
#if !arch(x86_64)
import MWDATCore
import MWDATMockDevice
#endif
import SwiftUI
import XCTest

@testable import CameraAccess

@MainActor
class ViewModelIntegrationTests: XCTestCase {

#if !arch(x86_64)
  private var mockDevice: MockRaybanMeta?
  private var cameraKit: MockCameraKit?

  override func setUp() async throws {
    try await super.setUp()
    try? Wearables.configure()

    // Pair mock device and set up camera kit
    let pairedMockDevice = MockDeviceKit.shared.pairRaybanMeta()
    mockDevice = pairedMockDevice
    cameraKit = pairedMockDevice.getCameraKit()

    // Power on and unfold the device to make it available
    pairedMockDevice.powerOn()
    pairedMockDevice.unfold()

    // Wait for device to be available in Wearables
    try await Task.sleep(nanoseconds: 1_000_000_000)
  }

  override func tearDown() async throws {
    MockDeviceKit.shared.pairedDevices.forEach { mockDevice in
      MockDeviceKit.shared.unpairDevice(mockDevice)
    }
    mockDevice = nil
    cameraKit = nil
    try await super.tearDown()
  }
#endif

  // MARK: - Video Streaming Flow Tests

  func testGeminiAudioConversionOwnsPCMOutputAfterSourceBufferLifetime() throws {
    func convertAudio() throws -> Data {
      guard let inputFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: 48_000,
        channels: 1,
        interleaved: false),
        let outputFormat = AVAudioFormat(
          commonFormat: .pcmFormatInt16,
          sampleRate: 16_000,
          channels: 1,
          interleaved: false),
        let input = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: 4_800),
        let converter = AVAudioConverter(from: inputFormat, to: outputFormat),
        let samples = input.floatChannelData?[0] else {
        throw NSError(domain: "CameraAccessTests", code: 1,
                      userInfo: [NSLocalizedDescriptionKey: "Could not create PCM test buffers."])
      }

      input.frameLength = 4_800
      for index in 0..<Int(input.frameLength) {
        samples[index] = 0.25 * sin(Float(index) * 2 * .pi * 440 / 48_000)
      }

      switch GeminiLiveSession.convert(input, using: converter, format: outputFormat) {
      case .success(let audio):
        return audio
      case .failure(let error):
        throw error
      }
    }

    let audio = try convertAudio()
    XCTAssertGreaterThan(audio.count, 2_000)
    XCTAssertEqual(audio.count % MemoryLayout<Int16>.size, 0)
    XCTAssertNotEqual(audio, Data(repeating: 0, count: audio.count))
  }

  func testGeminiPlaybackConvertsPCM16ToPlayerOutputFormat() {
    let data = Data(repeating: 0x20, count: 960)
    guard let outputFormat = AVAudioFormat(
      commonFormat: .pcmFormatFloat32,
      sampleRate: 48_000,
      channels: 2,
      interleaved: false) else {
      XCTFail("Could not create the simulated player output format.")
      return
    }

    switch GeminiLiveSession.convertPlaybackAudio(data, sampleRate: 24_000, to: outputFormat) {
    case .failure(let error):
      XCTFail("Playback conversion failed: \(error.localizedDescription)")
    case .success(let buffer):
      XCTAssertGreaterThan(buffer.frameLength, 0)
      XCTAssertEqual(buffer.format.sampleRate, 48_000)
      XCTAssertEqual(buffer.format.channelCount, 2)
      XCTAssertEqual(buffer.format.commonFormat, .pcmFormatFloat32)
      XCTAssertFalse(buffer.format.isInterleaved)
      XCTAssertNotNil(buffer.floatChannelData)
    }

    if case .success = GeminiLiveSession.convertPlaybackAudio(
      Data([0x20]),
      sampleRate: 24_000,
      to: outputFormat
    ) {
      XCTFail("Malformed PCM data must not produce a playback buffer.")
    }
  }

  func testMicrophoneCaptureCannotBeClaimedByWakeWordAndGeminiSimultaneously() {
    let wakeWordOwner = UUID()
    let geminiOwner = UUID()
    defer {
      MicrophoneCaptureCoordinator.release(wakeWordOwner)
      MicrophoneCaptureCoordinator.release(geminiOwner)
    }

    XCTAssertTrue(MicrophoneCaptureCoordinator.claim(wakeWordOwner))
    XCTAssertFalse(MicrophoneCaptureCoordinator.claim(geminiOwner))
    MicrophoneCaptureCoordinator.release(wakeWordOwner)
    XCTAssertTrue(MicrophoneCaptureCoordinator.claim(geminiOwner))
    XCTAssertFalse(MicrophoneCaptureCoordinator.claim(wakeWordOwner))
  }

  func testWakeWordInputFormatRejectsInvalidSampleRateChannelsAndEncoding() {
    XCTAssertTrue(MicrophoneCaptureCoordinator.isValidInputFormat(
      sampleRate: 48_000,
      channelCount: 1,
      commonFormat: .pcmFormatFloat32
    ))
    XCTAssertFalse(MicrophoneCaptureCoordinator.isValidInputFormat(
      sampleRate: .nan,
      channelCount: 1,
      commonFormat: .pcmFormatFloat32
    ))
    XCTAssertFalse(MicrophoneCaptureCoordinator.isValidInputFormat(
      sampleRate: 48_000,
      channelCount: 0,
      commonFormat: .pcmFormatFloat32
    ))
    XCTAssertFalse(MicrophoneCaptureCoordinator.isValidInputFormat(
      sampleRate: 48_000,
      channelCount: 1,
      commonFormat: .otherFormat
    ))
  }

  func testWakeWordMatchesSupportedPhrases() {
    XCTAssertTrue(WakeWordListener.matchesWakePhrase("Hey Gemini"))
    XCTAssertTrue(WakeWordListener.matchesWakePhrase("Hey Gemini, nasılsın?"))
    XCTAssertTrue(WakeWordListener.matchesWakePhrase("Gemini aç"))
    XCTAssertTrue(WakeWordListener.matchesWakePhrase("GEMİNİ AÇ"))
    XCTAssertFalse(WakeWordListener.matchesWakePhrase("Gemini kapat"))
  }

  func testGeminiStopCommandMatchesKapan() {
    XCTAssertTrue(GeminiLiveSession.matchesStopCommand("Kapan"))
    XCTAssertTrue(GeminiLiveSession.matchesStopCommand("Kapan, teşekkürler"))
    XCTAssertFalse(GeminiLiveSession.matchesStopCommand("Kapat"))
  }

#if !arch(x86_64)
  func testVideoStreamingFlow() async throws {
    guard let camera = cameraKit else {
      XCTFail("Mock device and camera should be available")
      return
    }

    guard let videoURL = Bundle(for: type(of: self)).url(forResource: "plant", withExtension: "mp4") else {
      XCTFail("Could not find resource in test bundle")
      return
    }

    // Setup camera feed
    await camera.setCameraFeed(fileURL: videoURL)

    let viewModel = StreamSessionViewModel(wearables: Wearables.shared)

    // Initially not streaming
    XCTAssertEqual(viewModel.streamingStatus, .stopped)
    XCTAssertFalse(viewModel.isStreaming)
    XCTAssertFalse(viewModel.hasReceivedFirstFrame)
    XCTAssertNil(viewModel.currentVideoFrame)

    // Start streaming session
    await viewModel.handleStartStreaming()

    // Wait for streaming to establish
    try await Task.sleep(nanoseconds: 10_000_000_000)

    // Verify streaming is active and receiving frames
    XCTAssertTrue(viewModel.isStreaming)
    XCTAssertTrue(viewModel.hasReceivedFirstFrame)
    XCTAssertNotNil(viewModel.currentVideoFrame)
    XCTAssertTrue([.streaming, .waiting].contains(viewModel.streamingStatus))

    // Stop streaming
    await viewModel.stopSession()

    // Wait for session to stop
    try await Task.sleep(nanoseconds: 1_000_000_000)

    // Verify streaming stopped (allow for final states to be stopped or waiting)
    XCTAssertFalse(viewModel.isStreaming)
    XCTAssertTrue([.stopped, .waiting].contains(viewModel.streamingStatus))
  }

  // MARK: - Photo Capture Flow Tests

  func testStreamingAndPhotoCaptureFlow() async throws {
    guard let camera = cameraKit else {
      XCTFail("Mock device and camera should be available")
      return
    }

    guard let videoURL = Bundle(for: type(of: self)).url(forResource: "plant", withExtension: "mp4") else {
      XCTFail("Could not find resource in test bundle")
      return
    }

    guard let imageURL = Bundle(for: type(of: self)).url(forResource: "plant", withExtension: "png") else {
      XCTFail("Could not find resource in test bundle")
      return
    }

    // Setup camera feed
    await camera.setCameraFeed(fileURL: videoURL)
    await camera.setCapturedImage(fileURL: imageURL)

    let viewModel = StreamSessionViewModel(wearables: Wearables.shared)

    // Initially not streaming
    XCTAssertEqual(viewModel.streamingStatus, .stopped)
    XCTAssertFalse(viewModel.isStreaming)
    XCTAssertFalse(viewModel.hasReceivedFirstFrame)
    XCTAssertNil(viewModel.currentVideoFrame)

    // Start streaming session
    await viewModel.handleStartStreaming()

    // Wait for streaming to establish
    try await Task.sleep(nanoseconds: 10_000_000_000)

    // Verify streaming is active and receiving frames
    XCTAssertTrue(viewModel.isStreaming)
    XCTAssertTrue(viewModel.hasReceivedFirstFrame)
    XCTAssertNotNil(viewModel.currentVideoFrame)
    XCTAssertTrue([.streaming, .waiting].contains(viewModel.streamingStatus))

    // Capture photo while streaming
    viewModel.capturePhoto()
    try await Task.sleep(nanoseconds: 10_000_000_000)

    // Verify photo captured while maintaining stream (allow for some timing flexibility)
    XCTAssertTrue(viewModel.capturedPhoto != nil)
    XCTAssertTrue(viewModel.showPhotoPreview)
    XCTAssertTrue(viewModel.isStreaming)

    // Dismiss photo and stop streaming
    viewModel.dismissPhotoPreview()
    XCTAssertFalse(viewModel.showPhotoPreview)
    XCTAssertNil(viewModel.capturedPhoto)

    await viewModel.stopSession()
    try await Task.sleep(nanoseconds: 1_000_000_000)

    XCTAssertFalse(viewModel.isStreaming)
    XCTAssertTrue([.stopped, .waiting].contains(viewModel.streamingStatus))
  }
#endif
}
