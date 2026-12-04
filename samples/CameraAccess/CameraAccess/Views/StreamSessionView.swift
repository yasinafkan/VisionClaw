/*
 * Copyright (c) Meta Platforms, Inc. and affiliates.
 * All rights reserved.
 *
 * This source code is licensed under the license found in the
 * LICENSE file in the root directory of this source tree.
 */

//
// StreamSessionView.swift
//
// The app's front door. Direct Gemini mode opens the camera and local wake-word
// listener without sending media until a session starts. Legacy mode continues
// to join the existing Gateway + LiveKit room.
//

import MWDATCore
import SwiftUI
import UIKit

struct StreamSessionView: View {
  let wearables: WearablesInterface?
  private let wearablesViewModel: WearablesViewModel?
  @StateObject private var viewModel: StreamSessionViewModel
  @StateObject private var liveKit = LiveKitSession()
  @Environment(\.scenePhase) private var scenePhase
  @AppStorage(CaptureSource.defaultsKey) private var captureSourceRaw = CaptureSource.iPhoneCamera.rawValue
  @AppStorage(IntelligenceEngine.defaultsKey) private var intelligenceRaw = IntelligenceEngine.openai.rawValue
  @AppStorage(VoiceConnectionMode.defaultsKey) private var connectionModeRaw = VoiceConnectionMode.directGemini.rawValue
  @AppStorage(SettingsManager.wakeWordEnabledKey) private var wakeWordEnabled = true
  @AppStorage(SettingsManager.backgroundWakeWordEnabledKey) private var backgroundWakeWordEnabled = false
  @AppStorage(SettingsManager.assistiveModeKey) private var assistiveMode = false
  @State private var glassesAutoStarted = false

  private var captureSource: CaptureSource {
    CaptureSource(rawValue: captureSourceRaw) ?? .iPhoneCamera
  }

  private var glassesPlaceholder: (title: String, caption: String) {
    switch viewModel.glassesIssue {
    case .sdkUnavailable:
      return ("Glasses unavailable", "The glasses SDK is not available on this device.")
    case .permissionNeeded:
      return ("Glasses permission needed", "Allow it in the Meta AI app.")
    case .hingesClosed:
      return ("Glasses folded", "Open the hinges to start streaming.")
    case .reconnecting:
      return ("Reconnecting to glasses", "Make sure your glasses are on and the hinges are open.")
    case nil:
      return ("Put on your glasses",
              "Open the hinges and put them on. The camera turns off when they're folded or off your face.")
    }
  }

  init(wearables: WearablesInterface?, wearablesVM: WearablesViewModel?) {
    self.wearables = wearables
    self.wearablesViewModel = wearablesVM
    self._viewModel = StateObject(wrappedValue: StreamSessionViewModel(wearables: wearables))
  }

  var body: some View {
    captureLifecycle
  }

  private var rootContent: some View {
    ZStack {
      if captureSource == .iPhoneCamera {
        LiveKitStreamView(session: liveKit)
      } else if viewModel.isStreaming {
        // Glasses are just another camera: same call screen, same agent, with
        // DAT frames bridged into the room via pushGlassesFrame.
        LiveKitStreamView(session: liveKit, glassesPlaceholder: glassesPlaceholder)
      } else if let wearablesViewModel {
        if wearablesViewModel.registrationState == .registered || wearablesViewModel.hasMockDevice {
          // No start-choice interstitial: registered glasses go straight to
          // the call screen, auto-starting the stream once per entry, then
          // re-attempting on a slow cadence while the glasses are asleep --
          // the placeholder is the only voice for the wait.
          LiveKitStreamView(session: liveKit, glassesPlaceholder: glassesPlaceholder)
            .task {
              guard !glassesAutoStarted else { return }
              glassesAutoStarted = true
              NSLog("[Stream] auto-start begin (waiting on glasses wake + BT handshake)")
              await viewModel.handleStartStreaming()
              // Poll fast so the loop reacts the instant the stream is up, and
              // re-attempt the start every ~10s while the glasses are still waking
              // (up to ~90s). The video itself is driven by the streamingStatus
              // onChange, so this loop only governs retries, not the reveal.
              for tick in 0..<180 {
                if viewModel.isStreaming || captureSource != .glasses { break }
                try? await Task.sleep(nanoseconds: 500_000_000)
                if tick > 0, tick % 20 == 0 { await viewModel.handleStartStreaming() }
              }
            }
        } else {
          HomeScreenView(viewModel: wearablesViewModel)
        }
      } else {
        Color.black.edgesIgnoringSafeArea(.all)
      }
    }
  }

  private var streamLifecycle: some View {
    rootContent
      .task {
        viewModel.onDecodedFrame = { [weak liveKit] pixelBuffer in
          liveKit?.pushGlassesFrame(pixelBuffer)
        }
        liveKit.updateWakeWordListening(isForeground: scenePhase == .active)
        if captureSource == .iPhoneCamera {
          if connectionModeRaw == VoiceConnectionMode.directGemini.rawValue {
            await liveKit.preparePreview()
          } else {
            await liveKit.start()
          }
        }
      }
      .onChange(of: scenePhase) { phase in
        liveKit.updateWakeWordListening(isForeground: phase == .active)
      }
      .onChange(of: viewModel.streamingStatus) { status in
        // Glasses mode: the call rides the DAT stream's lifecycle. Open the room
        // only once frames are actually flowing (.streaming), so the buffer-track
        // publish has a frame to settle its dimensions instead of timing out. A
        // transient .waiting (glasses briefly asleep) keeps the call alive; only
        // a real .stopped ends it. Gating on isStreaming (which is true during
        // .waiting) opened the room before any frame and made the publish race.
        guard captureSource == .glasses else { return }
        Task {
          if status == .streaming {
            if connectionModeRaw == VoiceConnectionMode.directGemini.rawValue {
              await liveKit.preparePreview()
            } else {
              await liveKit.start()
            }
          } else if status == .stopped, liveKit.isActive {
            await liveKit.stop()
          }
        }
      }
  }

  private var settingsLifecycle: some View {
    streamLifecycle
      .onChange(of: intelligenceRaw) { _ in
        // The brain is chosen at session start (room-token metadata), so a live
        // call redials itself to apply the switch -- the user flips a toggle and
        // three seconds later the other model picks up.
        Task {
          if liveKit.isActive {
            await liveKit.stop()
            await liveKit.start()
          }
        }
      }
      .onChange(of: connectionModeRaw) { newMode in
        Task {
          if liveKit.isActive { await liveKit.stop() }
          if newMode == VoiceConnectionMode.directGemini.rawValue {
            if captureSource == .iPhoneCamera || viewModel.isStreaming {
              await liveKit.preparePreview()
            }
            liveKit.updateWakeWordListening(isForeground: scenePhase == .active)
          } else if captureSource == .iPhoneCamera || viewModel.streamingStatus == .streaming {
            await liveKit.start()
          }
        }
      }
      .onChange(of: assistiveMode) { _ in
        // The prompt profile is fixed at session start too; redial like an
        // engine switch so the change is heard on the very next reply.
        Task {
          if liveKit.isActive {
            await liveKit.stop()
            await liveKit.start()
          }
        }
      }
      .onChange(of: wakeWordEnabled) { _ in
        liveKit.updateWakeWordListening(isForeground: scenePhase == .active)
      }
      .onChange(of: backgroundWakeWordEnabled) { _ in
        liveKit.updateWakeWordListening(isForeground: scenePhase == .active)
      }
  }

  private var commandLifecycle: some View {
    settingsLifecycle
      // Siri, Shortcuts and the Action Button (CallIntents.swift). Start never
      // hangs up a live call; in glasses mode it wakes the stream, whose
      // .streaming status opens the call as usual.
      .onReceive(CallCommands.shared.startRequests) { _ in
        Task {
          guard !liveKit.isActive else { return }
          if captureSource == .glasses, !viewModel.isStreaming {
            await viewModel.handleStartStreaming()
          } else {
            await liveKit.start()
          }
        }
      }
      .onReceive(CallCommands.shared.endRequests) { _ in
        Task {
          if liveKit.isActive { await liveKit.stop() }
        }
      }
  }

  private var captureLifecycle: some View {
    commandLifecycle
      .onChange(of: captureSourceRaw) { newRaw in
        glassesAutoStarted = false
        Task {
          if liveKit.isActive { await liveKit.stop() }
          if CaptureSource(rawValue: newRaw) == .iPhoneCamera {
            if viewModel.isStreaming { await viewModel.stopSession() }
            if connectionModeRaw == VoiceConnectionMode.directGemini.rawValue {
              await liveKit.preparePreview()
            } else {
              await liveKit.start()
            }
          } else {
            await liveKit.stop()
            if connectionModeRaw == VoiceConnectionMode.directGemini.rawValue,
               viewModel.streamingStatus == .streaming {
              await liveKit.preparePreview()
            }
          }
        }
      }
      .onChange(of: viewModel.glassesIssue) { issue in
        // The placeholder is the app's only voice for a dropped glasses link, so
        // read it out -- otherwise losing the stream is silent.
        guard captureSource == .glasses,
              issue == StreamSessionViewModel.GlassesIssue.reconnecting else { return }
        let placeholder = glassesPlaceholder
        A11y.announce("\(placeholder.title). \(placeholder.caption)")
      }
      .alert("Error", isPresented: $viewModel.showError) {
        Button("OK") { viewModel.dismissError() }
      } message: {
        Text(viewModel.errorMessage)
      }
  }
}
