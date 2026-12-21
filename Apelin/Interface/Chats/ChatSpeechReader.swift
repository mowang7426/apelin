import AVFoundation
import CryptoKit
import Foundation
import UIKit

/// Which step of playback failed and what the system said, kept short enough
/// to show in a notice.
struct SpeechReadError: Error {
    var step: String
    var code: String
}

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
    private var speechBackgroundTask = UIBackgroundTaskIdentifier.invalid
    private var speechBackgroundUsers = 0
    /// The file backing the sentence being played, so a player that only takes files has one.
    private var speechFile: URL?
    /// How many sentences in a row could not be spoken before the reader says so once.
    private var consecutiveFailures = 0
    /// Says the replies will not be spoken, so an enabled switch is not silently dead.
    @objc dynamic var onUnavailable: ((String) -> Void)?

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

    /// Speaks one fixed sentence, so Settings can tell a working reader from a
    /// silent one without waiting for a reply.
    func trySpeaking(_ text: String, report: @escaping (String?) -> Void) {
        stop()
        chatID = nil
        generation &+= 1
        let runGeneration = generation
        Task {
            do {
                let data = try await synthesize(text)
                guard generation == runGeneration else { report(nil); return }
                try await play(data)
                report(nil)
            } catch {
                report("\(error.localizedDescription) (\(Self.code(error)))")
            }
        }
    }

    private func synthesize(_ text: String) async throws -> Data {
        beginSpeechBackgroundTime()
        defer { endSpeechBackgroundTime() }
        for attempt in 0 ..< 2 {
            do { return try await EdgeSpeechService.shared.synthesize(text, refresh: attempt > 0) }
            catch {
                guard attempt == 0 else { throw error }
                try await Task.sleep(nanoseconds: 600_000_000)
            }
        }
        throw URLError(.unknown)
    }

    /// Covers short TTS network gaps while audio-background mode keeps active
    /// playback alive under lock screen or when the app is backgrounded.
    private func beginSpeechBackgroundTime() {
        speechBackgroundUsers += 1
        guard speechBackgroundTask == .invalid else { return }
        speechBackgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Synthesize Reply Speech") { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.speechBackgroundTask = .invalid
                self.speechBackgroundUsers = 0
                self.worker?.cancel()
                self.worker = nil
                self.queue.removeAll()
                self.pendingText = ""
                self.onUnavailable?("speech background time expired")
            }
        }
    }

    private func endSpeechBackgroundTime() {
        guard speechBackgroundUsers > 0 else { return }
        speechBackgroundUsers -= 1
        guard speechBackgroundUsers == 0, speechBackgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(speechBackgroundTask)
        speechBackgroundTask = .invalid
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
        if let speechFile { try? FileManager.default.removeItem(at: speechFile) }
        speechFile = nil
        playbackContinuation?.resume()
        playbackContinuation = nil
    }

    private func ingestLatestAssistant(in messages: [ChatMessage]) {
        guard let message = messages.last(where: { $0.role == .assistant && $0.failure == nil && !$0.text.isEmpty }),
              !baselineIDs.contains(message.id) else { return }
        let old = consumed[message.id] ?? ""
        let shared = message.text.commonPrefix(with: old).count
        let delta: String
        if shared == message.text.count {
            delta = ""
        } else if old.isEmpty || shared > old.count / 2 {
            // A provider may replace its draft wholesale. Whatever follows the part
            // already spoken is still new, so a rewritten tail is not lost.
            delta = String(message.text.dropFirst(shared))
        } else {
            // A draft swapped for unrelated text would otherwise be read twice.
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
            var nextSpeech: Task<(String, Data), Error>?
            var nextSpeechText: String?
            defer { nextSpeech?.cancel() }
            while !Task.isCancelled, generation == runGeneration, (!queue.isEmpty || nextSpeech != nil) {
                var prefetchedText: String?
                do {
                    let text: String
                    let data: Data
                    if let prefetched = nextSpeech {
                        prefetchedText = nextSpeechText
                        nextSpeech = nil
                        nextSpeechText = nil
                        (text, data) = try await prefetched.value
                        prefetchedText = nil
                    } else {
                        text = queue.removeFirst()
                        data = try await synthesize(text)
                    }
                    try Task.checkCancellation()
                    guard generation == runGeneration else { return }
                    // Fetch the next sentence while this one is audibly playing;
                    // active audio keeps iOS in the audio background mode across
                    // the usual short network gap between sentences.
                    if !queue.isEmpty {
                        let upcoming = queue.removeFirst()
                        nextSpeechText = upcoming
                        nextSpeech = Task { [weak self] in
                            guard let self else { throw CancellationError() }
                            return (upcoming, try await self.synthesize(upcoming))
                        }
                    }
                    try await play(data)
                    consecutiveFailures = 0
                } catch {
                    guard !Task.isCancelled, generation == runGeneration else { return }
                    if let prefetchedText { queue.insert(prefetchedText, at: 0) }
                    consecutiveFailures += 1
                    NSLog("[ApelinSpeech] Speech failed (%d in a row): %@", consecutiveFailures, error.localizedDescription)
                    if consecutiveFailures >= 3 {
                        let reason = "\(error.localizedDescription) (\(Self.code(error)))"
                        stop()
                        onUnavailable?(reason)
                        return
                    }
                }
            }
            if generation == runGeneration { worker = nil }
        }
    }

    /// `AVAudioPlayer(data:)` rejects an MP3 buffer on some routes with a bare
    /// OSStatus -50. Writing the same bytes to a file and letting the player read
    /// it takes the path Apple's own decoders expect.
    private func makePlayer(from data: Data) throws -> (AVAudioPlayer, URL?) {
        // The file route is what Apple's decoders expect; a data player that
        // "succeeds" but has no duration is a failure in disguise.
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("apelin-speech-\(UUID().uuidString).mp3")
        do {
            try data.write(to: file, options: .atomic)
            let audio = try AVAudioPlayer(contentsOf: file)
            audio.prepareToPlay()
            guard audio.duration.isFinite, audio.duration > 0 else { throw SpeechReadError(step: "decode", code: "duration") }
            return (audio, file)
        } catch {
            try? FileManager.default.removeItem(at: file)
            if let speech = error as? SpeechReadError { throw speech }
            throw SpeechReadError(step: "decode", code: Self.code(error))
        }
    }

    /// The numeric status behind a speech failure, so a notice can say what broke.
    static func code(_ error: Error) -> String {
        if let error = error as? SpeechReadError { return "\(error.step) \(error.code)" }
        let ns = error as NSError
        // CoreAudio reports failures in NSOSStatusErrorDomain; the literal avoids
        // a platform-specific constant.
        if ns.domain == "NSOSStatusErrorDomain" { return "\(ns.code)" }
        if ns.domain == NSURLErrorDomain { return "url \(ns.code)" }
        return "\(ns.domain) \(ns.code)"
    }

    private func play(_ data: Data) async throws {
        try Task.checkCancellation()
        let session = AVAudioSession.sharedInstance()
        // A tweak or a route that refuses spoken audio answers with a bare
        // OSStatus -50. Playback usually still works, so a refused setup is
        // reported in the log and the sentence is played anyway.
        for attempt in 0 ..< 2 {
            do {
                try session.setCategory(.playback, mode: attempt == 0 ? .spokenAudio : .default, options: [.duckOthers])
                try session.setActive(true)
                break
            } catch {
                NSLog("[ApelinSpeech] Audio session (%@) refused: %@", attempt == 0 ? "spoken" : "plain", Self.code(error))
            }
        }
        let (audio, file) = try makePlayer(from: data)
        speechFile = file
        player = audio
        audio.delegate = self
        // A player that never reports its end must not stop every later sentence.
        let watchdog = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64((audio.duration + 5) * 1_000_000_000))
            guard !Task.isCancelled else { return }
            await MainActor.run { self?.finishPlayback(of: audio) }
        }
        defer { watchdog.cancel() }
        await withCheckedContinuation { continuation in
            playbackContinuation = continuation
            if !audio.play() {
                playbackContinuation = nil
                continuation.resume()
            }
        }
        try Task.checkCancellation()
    }

    private func finishPlayback(of audio: AVAudioPlayer) {
        guard player === audio else { return }
        player?.stop()
        player = nil
        if let speechFile { try? FileManager.default.removeItem(at: speechFile) }
        speechFile = nil
        playbackContinuation?.resume()
        playbackContinuation = nil
    }

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully _: Bool) {
        finishPlayback(of: player)
    }

    func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        if let error { NSLog("[ApelinSpeech] Audio decode failed: %@", error.localizedDescription) }
        finishPlayback(of: player)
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

    func synthesize(_ text: String, refresh: Bool = false) async throws -> Data {
        if refresh { bearer = "" }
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
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            throw URLError(status == 401 || status == 403 ? .userAuthenticationRequired : .badServerResponse)
        }
        // A 200 with a page or an empty body is not audio, and the player would
        // only say OSStatus -50 about it later.
        guard Self.looksLikeMP3(data) else { throw SpeechReadError(step: "response", code: "not audio") }
        return data
    }

    /// MP3 frames start with 0xFF Ex, or an ID3 tag; Edge answers either way.
    static func looksLikeMP3(_ data: Data) -> Bool {
        guard data.count > 128 else { return false }
        let head = [UInt8](data.prefix(4))
        if head.count >= 3, head[0] == 0x49, head[1] == 0x44, head[2] == 0x33 { return true }
        return head.count >= 2 && head[0] == 0xFF && (head[1] & 0xE0) == 0xE0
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
