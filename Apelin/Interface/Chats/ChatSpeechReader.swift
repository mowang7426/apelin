import AVFoundation
import CryptoKit
import Foundation

/// Streams assistant text to Edge TTS in sentence-sized pieces, using one fixed Chinese voice.
@MainActor
final class ChatSpeechReader: NSObject, AVAudioPlayerDelegate {
    static let shared = ChatSpeechReader()

    private var chatID: UUID?
    private var wasWorking = false
    private var baselineIDs = Set<UUID>()
    private var consumed: [UUID: String] = [:]
    private var pendingText = ""
    private var isInsideCodeFence = false
    private var queue: [String] = []
    private var worker: Task<Void, Never>?
    private var player: AVAudioPlayer?
    private var playbackContinuation: CheckedContinuation<Void, Never>?
    private var generation = 0

    func observe(chatID: UUID, messages: [ChatMessage], isWorking: Bool) {
        guard ChatVoiceReadingStore.isEnabled else { stop(); return }
        if self.chatID != chatID {
            stop()
            self.chatID = chatID
        }
        if isWorking, !wasWorking {
            baselineIDs = Set(messages.filter { $0.role == .assistant }.map(\.id))
            consumed.removeAll()
            isInsideCodeFence = false
            wasWorking = true
        }
        if wasWorking {
            ingestLatestAssistant(in: messages)
        }
        guard !isWorking else { return }
        if wasWorking {
            enqueue(Self.takeSentences(from: &pendingText, final: true, insideCode: &isInsideCodeFence))
            wasWorking = false
            baselineIDs.removeAll()
            consumed.removeAll()
        }
    }

    func stop() {
        generation &+= 1
        worker?.cancel()
        worker = nil
        queue.removeAll()
        pendingText = ""
        wasWorking = false
        baselineIDs.removeAll()
        consumed.removeAll()
        player?.stop()
        player = nil
        playbackContinuation?.resume()
        playbackContinuation = nil
    }

    private func ingestLatestAssistant(in messages: [ChatMessage]) {
        guard let message = messages.last(where: { $0.role == .assistant && $0.failure == nil && !$0.text.isEmpty }),
              !baselineIDs.contains(message.id) else { return }
        let old = consumed[message.id] ?? ""
        let delta: String
        if message.text.hasPrefix(old) {
            delta = String(message.text.dropFirst(old.count))
        } else if old.isEmpty {
            delta = message.text
        } else {
            // A provider may replace its streamed draft with its final message. Do not reread it.
            delta = ""
        }
        guard !delta.isEmpty else { return }
        consumed[message.id] = message.text
        pendingText += delta
        enqueue(Self.takeSentences(from: &pendingText, final: false, insideCode: &isInsideCodeFence))
    }

    private func enqueue(_ chunks: [String]) {
        queue.append(contentsOf: chunks)
        guard worker == nil, !queue.isEmpty else { return }
        let runGeneration = generation
        worker = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled, generation == runGeneration, !queue.isEmpty {
                let text = queue.removeFirst()
                do {
                    let data = try await EdgeSpeechService.shared.synthesize(text)
                    try Task.checkCancellation()
                    guard generation == runGeneration else { return }
                    try await play(data)
                } catch {
                    if !Task.isCancelled { NSLog("[ApelinSpeech] Edge TTS request failed: %@", error.localizedDescription) }
                }
            }
            if generation == runGeneration { worker = nil }
        }
    }

    private func play(_ data: Data) async throws {
        try Task.checkCancellation()
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playback, mode: .spokenAudio, options: [.duckOthers, .allowBluetooth, .allowAirPlay])
        try session.setActive(true)
        let audio = try AVAudioPlayer(data: data)
        player = audio
        audio.delegate = self
        audio.prepareToPlay()
        await withCheckedContinuation { continuation in
            playbackContinuation = continuation
            if !audio.play() {
                playbackContinuation = nil
                continuation.resume()
            }
        }
        try Task.checkCancellation()
    }

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        guard self.player === player else { return }
        self.player = nil
        playbackContinuation?.resume()
        playbackContinuation = nil
    }

    func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        guard self.player === player else { return }
        self.player = nil
        playbackContinuation?.resume()
        playbackContinuation = nil
        if let error { NSLog("[ApelinSpeech] Audio decode failed: %@", error.localizedDescription) }
    }

    static func takeSentences(from buffer: inout String, final: Bool, insideCode: inout Bool) -> [String] {
        let input = buffer
        buffer = ""
        var result: [String] = []
        var current = ""
        var index = input.startIndex
        while index < input.endIndex {
            if input[index...].hasPrefix("```") {
                insideCode.toggle()
                if insideCode { current += "代码块已省略。" }
                index = input.index(index, offsetBy: 3)
                continue
            }
            let character = input[index]
            index = input.index(after: index)
            guard !insideCode else { continue }
            current.append(character)
            let boundary = "。！？!?；;".contains(character) || (character == "." && current.count > 1)
            if boundary || current.count >= 220 {
                let clean = readableText(current)
                if !clean.isEmpty { result.append(clean) }
                current = ""
            }
        }
        buffer = current
        if final {
            insideCode = false
            let clean = readableText(buffer)
            if !clean.isEmpty { result.append(clean) }
            buffer = ""
        }
        return result
    }

    private static func readableText(_ source: String) -> String {
        var text = source
        for (pattern, replacement) in [
            (#"```[\s\S]*?```"#, "代码块已省略。"),
            (#"!\[([^\]]*)\]\([^)]*\)"#, "$1"),
            (#"\[([^\]]+)\]\([^)]*\)"#, "$1"),
            (#"https?://\S+"#, "链接"),
            (#"<[^>]+>"#, ""),
            (#"(^|\s)[#>*_`~]+"#, "$1"),
        ] {
            text = text.replacingOccurrences(of: pattern, with: replacement, options: .regularExpression)
        }
        return text.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

private actor EdgeSpeechService {
    static let shared = EdgeSpeechService()
    private let endpoint = URL(string: "https://dev.microsofttranslator.com/apps/endpoint?api-version=1.0")!
    private let signingKey = Data(base64Encoded: "oik6PdDdMnOXemTbwvMn9de/h9lFnfBaCWbGMMZqqoSaQaqUOqjVGm5NqsmjcBI1x+sS9ugjB55HEJWRiFXYFw==")!
    private var region = "eastasia"
    private var bearer = ""
    private var expiresAt = Date.distantPast

    func synthesize(_ text: String) async throws -> Data {
        let token = try await authorization()
        let url = URL(string: "https://\(region).tts.speech.microsoft.com/cognitiveservices/v1")!
        let escaped = text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;").replacingOccurrences(of: "'", with: "&apos;")
        let ssml = "<speak xmlns='http://www.w3.org/2001/10/synthesis' xmlns:mstts='http://www.w3.org/2001/mstts' version='1.0' xml:lang='zh-CN'><voice name='zh-CN-XiaoxiaoNeural'><mstts:express-as style='general'><prosody rate='+0%' pitch='+0Hz'>\(escaped)</prosody></mstts:express-as></voice></speak>"
        var request = URLRequest(url: url, timeoutInterval: 60)
        request.httpMethod = "POST"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/ssml+xml", forHTTPHeaderField: "Content-Type")
        request.setValue("audio-24khz-48kbitrate-mono-mp3", forHTTPHeaderField: "X-Microsoft-OutputFormat")
        request.setValue("Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 Chrome/127.0.0.0 Safari/537.36 Edg/127.0.0.0", forHTTPHeaderField: "User-Agent")
        request.httpBody = Data(ssml.utf8)
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let response = response as? HTTPURLResponse, (200..<300).contains(response.statusCode), !data.isEmpty else {
            throw URLError(.badServerResponse)
        }
        return data
    }

    private func authorization() async throws -> String {
        if !bearer.isEmpty, expiresAt.timeIntervalSinceNow > 30 { return bearer }
        let id = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let trace = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let date = Self.dateString(Date())
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.!~*'()")
        let signedURL = String(endpoint.absoluteString.dropFirst("https://".count))
            .addingPercentEncoding(withAllowedCharacters: allowed) ?? endpoint.host ?? ""
        let payload = ("MSTranslatorAndroidApp" + signedURL + date + id).lowercased()
        let signature = HMAC<SHA256>.authenticationCode(for: Data(payload.utf8), using: SymmetricKey(data: signingKey))
        let signatureHeader = "MSTranslatorAndroidApp::\(Data(signature).base64EncodedString())::\(date.lowercased())::\(id)"
        var request = URLRequest(url: endpoint, timeoutInterval: 20)
        request.httpMethod = "POST"
        request.setValue("zh-Hans", forHTTPHeaderField: "Accept-Language")
        request.setValue("4.0.530a 5fe1dc6c", forHTTPHeaderField: "X-ClientVersion")
        request.setValue("0f04d16a175c411e", forHTTPHeaderField: "X-UserId")
        request.setValue("zh-Hans-CN", forHTTPHeaderField: "X-HomeGeographicRegion")
        request.setValue(trace, forHTTPHeaderField: "X-ClientTraceId")
        request.setValue(signatureHeader, forHTTPHeaderField: "X-MT-Signature")
        request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.setValue("Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 Chrome/127.0.0.0 Safari/537.36 Edg/127.0.0.0", forHTTPHeaderField: "User-Agent")
        request.httpBody = Data()
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let response = response as? HTTPURLResponse, (200..<300).contains(response.statusCode),
              let json = try JSONSerialization.jsonObject(with: data) as? [String: String],
              let newRegion = json["r"], let newBearer = json["t"], !newBearer.isEmpty else {
            throw URLError(.userAuthenticationRequired)
        }
        region = newRegion
        bearer = newBearer
        expiresAt = Self.jwtExpiry(newBearer) ?? Date().addingTimeInterval(5 * 60)
        return bearer
    }

    private static func dateString(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        return formatter.string(from: date)
    }

    private static func jwtExpiry(_ token: String) -> Date? {
        let parts = token.split(separator: ".")
        guard parts.count > 1 else { return nil }
        var body = String(parts[1]).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while body.count % 4 != 0 { body.append("=") }
        guard let data = Data(base64Encoded: body), let json = try? JSONSerialization.jsonObject(with: data) as? [String: Double], let exp = json["exp"] else { return nil }
        return Date(timeIntervalSince1970: exp)
    }
}
