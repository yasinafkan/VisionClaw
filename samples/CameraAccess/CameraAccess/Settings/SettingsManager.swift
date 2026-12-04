import Foundation
import Security

/// Which action-agent backend the app talks to. Both speak the same protocol;
/// only the endpoint and token differ.
/// Order matters: `allCases` drives the picker, and the first segment reads as
/// the primary option. Cloud leads because it is the default.
enum AgentBackend: String, CaseIterable {
  case cloud = "Cloud"
  case selfHosted = "Self-hosted"
}

enum VoiceConnectionMode: String, CaseIterable {
  case directGemini = "directGemini"
  case legacyGateway = "legacyGateway"

  static let defaultsKey = "voiceConnectionMode"

  var label: String {
    switch self {
    case .directGemini: return "Direct Gemini"
    case .legacyGateway: return "Legacy gateway"
    }
  }
}


/// Which realtime model answers in the legacy Gateway connection. The choice
/// travels to the agent worker as room-token metadata.
// OpenAI is the default engine. The picker renders allCases in declaration
// order, so listing it first also makes it the left-hand segment.
enum IntelligenceEngine: String, CaseIterable {
  case openai = "openai"
  case gemini = "gemini"

  static let defaultsKey = "intelligenceEngine"

  var label: String {
    switch self {
    case .openai: return "OpenAI"
    case .gemini: return "Gemini"
    }
  }
}

/// Where video comes from. The app is a vision assistant first -- it opens
/// looking at the world through the phone -- and glasses are one capture
/// source, selected here, rather than a mode the user must decide about at
/// launch. Raw values are stored in UserDefaults under `captureSource`, which
/// views also observe via @AppStorage so a change applies without a relaunch.
enum CaptureSource: String, CaseIterable {
  case iPhoneCamera = "iphone"
  case glasses = "glasses"

  static let defaultsKey = "captureSource"

  var label: String {
    switch self {
    case .iPhoneCamera: return "iPhone Camera"
    case .glasses: return "Glasses"
    }
  }
}

final class SettingsManager {
  static let shared = SettingsManager()

  private let defaults = UserDefaults.standard

  private enum Key: String {
    case geminiAPIKey
    case agentBackend
    case openClawHost
    case openClawPort
    case openClawHookToken
    case openClawGatewayToken
    case cloudGatewayURL
    case cloudGatewayToken
    case accountEmail
    case accountStatus
    case geminiSystemPrompt
    case speakerOutputEnabled
    case videoStreamingEnabled
    case proactiveNotificationsEnabled
  }

  private init() {}

  // MARK: - Gemini

  var geminiAPIKey: String {
    get {
      do {
        if let key = try KeychainSecret.read(account: Key.geminiAPIKey.rawValue) { return key }
      } catch {
        NSLog("[Settings] Gemini keychain read failed: %@", error.localizedDescription)
      }

      let legacyKey = defaults.string(forKey: Key.geminiAPIKey.rawValue) ?? ""
      if !legacyKey.isEmpty && !legacyKey.hasPrefix("YOUR_") {
        do {
          try KeychainSecret.write(legacyKey, account: Key.geminiAPIKey.rawValue)
          defaults.removeObject(forKey: Key.geminiAPIKey.rawValue)
        } catch {
          NSLog("[Settings] Gemini key migration failed: %@", error.localizedDescription)
        }
      }
      return legacyKey
    }
    set {
      do {
        try KeychainSecret.write(newValue, account: Key.geminiAPIKey.rawValue)
        defaults.removeObject(forKey: Key.geminiAPIKey.rawValue)
      } catch {
        NSLog("[Settings] Gemini keychain write failed: %@", error.localizedDescription)
      }
    }
  }

  func saveGeminiAPIKey(_ key: String) throws {
    try KeychainSecret.write(key, account: Key.geminiAPIKey.rawValue)
    defaults.removeObject(forKey: Key.geminiAPIKey.rawValue)
  }

  var voiceConnectionMode: VoiceConnectionMode {
    get {
      guard let raw = defaults.string(forKey: VoiceConnectionMode.defaultsKey),
            let mode = VoiceConnectionMode(rawValue: raw) else { return .directGemini }
      return mode
    }
    set { defaults.set(newValue.rawValue, forKey: VoiceConnectionMode.defaultsKey) }
  }

  var geminiSystemPrompt: String {
    get { defaults.string(forKey: Key.geminiSystemPrompt.rawValue) ?? "" }
    set { defaults.set(newValue, forKey: Key.geminiSystemPrompt.rawValue) }
  }

  // MARK: - OpenClaw

  var openClawHost: String {
    get { defaults.string(forKey: Key.openClawHost.rawValue) ?? Secrets.openClawHost }
    set { defaults.set(newValue, forKey: Key.openClawHost.rawValue) }
  }

  var openClawPort: Int {
    get {
      let stored = defaults.integer(forKey: Key.openClawPort.rawValue)
      return stored != 0 ? stored : Secrets.openClawPort
    }
    set { defaults.set(newValue, forKey: Key.openClawPort.rawValue) }
  }

  var openClawHookToken: String {
    get { defaults.string(forKey: Key.openClawHookToken.rawValue) ?? Secrets.openClawHookToken }
    set { defaults.set(newValue, forKey: Key.openClawHookToken.rawValue) }
  }

  var openClawGatewayToken: String {
    get { defaults.string(forKey: Key.openClawGatewayToken.rawValue) ?? Secrets.openClawGatewayToken }
    set { defaults.set(newValue, forKey: Key.openClawGatewayToken.rawValue) }
  }

  // MARK: - Agent backend selection

  var intelligenceEngine: IntelligenceEngine {
    get {
      guard let raw = defaults.string(forKey: IntelligenceEngine.defaultsKey),
            let engine = IntelligenceEngine(rawValue: raw) else { return .openai }
      return engine
    }
    set { defaults.set(newValue.rawValue, forKey: IntelligenceEngine.defaultsKey) }
  }

  var captureSource: CaptureSource {
    get {
      guard let raw = defaults.string(forKey: CaptureSource.defaultsKey),
            let source = CaptureSource(rawValue: raw) else { return .iPhoneCamera }
      return source
    }
    set { defaults.set(newValue.rawValue, forKey: CaptureSource.defaultsKey) }
  }

  static let showCaptionsKey = "showCaptions"
  static let wakeWordEnabledKey = "wakeWordEnabled"
  static let backgroundWakeWordEnabledKey = "backgroundWakeWordEnabled"

  var wakeWordEnabled: Bool {
    get { defaults.object(forKey: Self.wakeWordEnabledKey) as? Bool ?? true }
    set { defaults.set(newValue, forKey: Self.wakeWordEnabledKey) }
  }

  var backgroundWakeWordEnabled: Bool {
    get { defaults.bool(forKey: Self.backgroundWakeWordEnabledKey) }
    set { defaults.set(newValue, forKey: Self.backgroundWakeWordEnabledKey) }
  }

  /// Assistive mode, for blind and low-vision users: the agent switches to a
  /// speech-first prompt (clock directions, verbatim reading, no safety claims)
  /// and the call plays short audio cues for state changes. Off by default, so
  /// everyone else's experience is unchanged. Views observe it via @AppStorage.
  static let assistiveModeKey = "assistiveMode"

  var assistiveMode: Bool {
    get { defaults.bool(forKey: Self.assistiveModeKey) }
    set { defaults.set(newValue, forKey: Self.assistiveModeKey) }
  }

  var showCaptions: Bool {
    get { defaults.object(forKey: Self.showCaptionsKey) as? Bool ?? true }
    set { defaults.set(newValue, forKey: Self.showCaptionsKey) }
  }

  /// Cloud by default: the hosted gateway needs nothing installed and keeps
  /// working with the phone away from home, which self-hosting cannot do.
  var agentBackend: AgentBackend {
    get {
      guard let raw = defaults.string(forKey: Key.agentBackend.rawValue),
            let backend = AgentBackend(rawValue: raw) else { return .cloud }
      return backend
    }
    set { defaults.set(newValue.rawValue, forKey: Key.agentBackend.rawValue) }
  }

  /// Full base URL of the hosted gateway, scheme included (e.g. "https://gw.example.com" or "http://1.2.3.4:8788").
  var cloudGatewayURL: String {
    get { defaults.string(forKey: Key.cloudGatewayURL.rawValue) ?? Secrets.cloudGatewayURL }
    set { defaults.set(newValue, forKey: Key.cloudGatewayURL.rawValue) }
  }

  var cloudGatewayToken: String {
    get { defaults.string(forKey: Key.cloudGatewayToken.rawValue) ?? Secrets.cloudGatewayToken }
    set { defaults.set(newValue, forKey: Key.cloudGatewayToken.rawValue) }
  }

  // MARK: - Account (Google sign-in)

  /// Email of the Google account that created this app's gateway credential.
  var accountEmail: String? {
    get { defaults.string(forKey: Key.accountEmail.rawValue) }
    set { defaults.set(newValue, forKey: Key.accountEmail.rawValue) }
  }

  /// approved | pending | revoked, as last reported by the gateway.
  var accountStatus: String? {
    get { defaults.string(forKey: Key.accountStatus.rawValue) }
    set { defaults.set(newValue, forKey: Key.accountStatus.rawValue) }
  }

  // MARK: - Audio

  var speakerOutputEnabled: Bool {
    get { defaults.bool(forKey: Key.speakerOutputEnabled.rawValue) }
    set { defaults.set(newValue, forKey: Key.speakerOutputEnabled.rawValue) }
  }

  // MARK: - Video

  var videoStreamingEnabled: Bool {
    get { defaults.object(forKey: Key.videoStreamingEnabled.rawValue) as? Bool ?? true }
    set { defaults.set(newValue, forKey: Key.videoStreamingEnabled.rawValue) }
  }

  // MARK: - Notifications

  var proactiveNotificationsEnabled: Bool {
    get { defaults.object(forKey: Key.proactiveNotificationsEnabled.rawValue) as? Bool ?? true }
    set { defaults.set(newValue, forKey: Key.proactiveNotificationsEnabled.rawValue) }
  }

  // MARK: - Reset

  func resetAll() {
    do {
      try KeychainSecret.delete(account: Key.geminiAPIKey.rawValue)
    } catch {
      NSLog("[Settings] Gemini keychain delete failed: %@", error.localizedDescription)
    }
    for key in [Key.geminiAPIKey, .geminiSystemPrompt, .agentBackend, .openClawHost, .openClawPort,
                .openClawHookToken, .openClawGatewayToken, .cloudGatewayURL, .cloudGatewayToken,
                .accountEmail, .accountStatus,
                .speakerOutputEnabled, .videoStreamingEnabled,
                .proactiveNotificationsEnabled] {
      defaults.removeObject(forKey: key.rawValue)
    }
    defaults.removeObject(forKey: Self.assistiveModeKey)
    defaults.removeObject(forKey: Self.wakeWordEnabledKey)
    defaults.removeObject(forKey: VoiceConnectionMode.defaultsKey)
  }
}

private enum KeychainSecret {
  static func read(account: String) throws -> String? {
    let query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: Bundle.main.bundleIdentifier ?? "VisionClaw",
      kSecAttrAccount as String: account,
      kSecReturnData as String: true,
      kSecMatchLimit as String: kSecMatchLimitOne,
    ]
    var result: CFTypeRef?
    let status = SecItemCopyMatching(query as CFDictionary, &result)
    if status == errSecItemNotFound { return nil }
    guard status == errSecSuccess else {
      throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
    }
    guard let data = result as? Data, let value = String(data: data, encoding: .utf8) else {
      throw NSError(domain: "VisionClaw.Keychain", code: 1)
    }
    return value
  }

  static func write(_ value: String, account: String) throws {
    let service = Bundle.main.bundleIdentifier ?? "VisionClaw"
    let query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccount as String: account,
    ]
    let data = Data(value.utf8)
    let attributes: [String: Any] = [
      kSecValueData as String: data,
      kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
    ]
    let updateStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
    if updateStatus == errSecItemNotFound {
      var insert = query
      insert.merge(attributes) { _, new in new }
      let addStatus = SecItemAdd(insert as CFDictionary, nil)
      guard addStatus == errSecSuccess else {
        throw NSError(domain: NSOSStatusErrorDomain, code: Int(addStatus))
      }
    } else if updateStatus != errSecSuccess {
      throw NSError(domain: NSOSStatusErrorDomain, code: Int(updateStatus))
    }
  }

  static func delete(account: String) throws {
    let query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: Bundle.main.bundleIdentifier ?? "VisionClaw",
      kSecAttrAccount as String: account,
    ]
    let status = SecItemDelete(query as CFDictionary)
    guard status == errSecSuccess || status == errSecItemNotFound else {
      throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
    }
  }
}
