import Foundation

enum ChatVoiceReadingStore {
    private static let key = "chat.voiceReading.enabled"

    static var isEnabled: Bool {
        UserDefaults.standard.object(forKey: key) as? Bool ?? true
    }

    static func setEnabled(_ enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: key)
        NotificationCenter.default.post(name: .chatVoiceReadingChanged, object: nil)
    }
}

extension Notification.Name {
    static let chatVoiceReadingChanged = Notification.Name("chatVoiceReadingChanged")
}
