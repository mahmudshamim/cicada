import Foundation

/// 实时语音翻译: the other side's sentences interpreted speech to speech, as Google Meet does, so
/// what you hear starts about a second and a half after each sentence instead of after it is
/// written, translated and read. UI-free; the app hands it each sentence Cicada cut (16 kHz mono)
/// and plays the spoken reply (24 kHz mono 16-bit PCM) as it streams in.
///
/// Gemini Live over a WebSocket (the one AI path that isn't a `LingClient` request: a live session
/// has no request to gate). What the probes showed (2026-11, gemini-3.1-flash-live-preview):
/// - the model's own end-of-speech detection waits for a long pause a fast speaker never makes, so
///   automatic detection is off and each sentence is sent between `activityStart` and `activityEnd`;
/// - audio sent while it is still speaking is lost, so sentences queue and go one at a time, each
///   once the one before is `turnComplete`;
/// - a sentence of near silence is answered with one it made up, so those are never sent.
@MainActor
final class LiveInterpreter {
    struct Config: Equatable {
        var key: String
        var model: String
        /// Languages by English name ("English", "Bengali"); source nil: whatever is spoken.
        var source: String?
        var target: String
    }

    /// Spoken translation as it arrives: 24 kHz mono 16-bit little-endian PCM.
    var onAudio: ((Data) -> Void)?
    /// What was said, as the model wrote it, once a sentence is done (for the log).
    var onTurn: ((_ heard: String, _ said: String) -> Void)?
    /// What the model has said so far in this turn, as it is written (it trails the audio a little).
    var onSaid: ((String) -> Void)?
    /// A session couldn't be opened or broke (wrong key, no access to the model, offline).
    var onProblem: ((String) -> Void)?
    /// Every sentence given has been answered (or given up on).
    var onIdle: (() -> Void)?

    var idle: Bool { !busy && queue.isEmpty }

    /// Opens the session ahead of the first sentence, so it doesn't wait for the handshake.
    func warm(_ config: Config) {
        if config != self.config { close(); self.config = config }
        if socket == nil, Date() >= retryAt { connect(config) }
    }

    /// Sentences waiting while one is interpreted go together as one turn (a turn costs a second
    /// or two to start, and dropping them lost half of a fast speaker). Past this much audio
    /// waiting, the oldest go: the interpreter would fall too far behind.
    static let maxWaiting: TimeInterval = 15

    private struct Sentence { let id: Int; let pcm: Data; let at: Date }
    private var queue: [Sentence] = []
    private var config: Config?
    private var socket: URLSessionWebSocketTask?
    private var ready = false
    private var busy = false
    private var sentAt: Date?
    private var current: Int?
    private var firstAudio = false
    private var heard = "", said = ""
    /// Bumped by `stop` and on every new session: replies of an old one are ignored.
    private var generation = 0
    private var failures = 0
    private var retryAt = Date.distantPast

    /// One sentence Cicada cut, as 16 kHz mono floats.
    func add(id: Int, samples: [Float], config: Config) {
        guard Self.hasSpeech(samples) else { return }
        add(id: id, pcm: Self.pcm16(samples), config: config)
    }

    /// One utterance already as 16 kHz mono 16-bit PCM (the talk key's press, checked for speech).
    func add(id: Int, pcm: Data, config: Config) {
        if config != self.config {
            if self.config != nil { debugLog("live: settings changed, new session") }
            close()
            self.config = config
        }
        queue.append(Sentence(id: id, pcm: pcm, at: Date()))
        // Far behind: the oldest waiting go first; the newest is always kept.
        while queue.count > 1, Double(queue.reduce(0) { $0 + $1.pcm.count }) / 32000 > Self.maxWaiting {
            debugLog("live: far behind, sentence \(queue[0].id) skipped")
            queue.removeFirst()
        }
        pump()
    }

    // MARK: Streamed turn (the talk key)

    private var streaming = false
    private var streamStarted = false
    private var endPending = false
    private var pending = Data()
    /// The turn's replies are to be thrown away (the press was cancelled).
    private var ignoring = false
    /// Earlier turns still answering when a new press began: their replies come first and are
    /// not this press's.
    private var staleTurns = 0

    /// The talk key went down: a turn opens now and its audio follows as it is said, so the
    /// reply starts about a second after the key comes up instead of after the whole press is sent.
    func beginTurn(config: Config) {
        if config != self.config { close(); self.config = config }
        queue.removeAll()
        // A press while the last reply is still coming: that one is over for us.
        if busy { staleTurns += 1 }
        ignoring = false
        streaming = true
        streamStarted = false
        endPending = false
        pending = Data()
        busy = true
        current = nil
        firstAudio = false
        heard = ""
        said = ""
        sentAt = nil
        if socket == nil { connect(config) } else if ready { startStream() }
    }

    /// A piece of the press as it is said (16 kHz mono 16-bit), sent in tenths of a second.
    func stream(_ pcm: Data) {
        guard streaming else { return }
        pending.append(pcm)
        if streamStarted, pending.count >= 3200 { flushAudio() }
    }

    /// The key came up: the turn ends and the reply comes.
    func endTurn() {
        guard streaming else { return }
        if streamStarted { finishStream() } else { endPending = true }
    }

    /// The press was cancelled (or let go and dropped by the checks): its reply is thrown away.
    func cancelTurn() {
        guard streaming || busy else { return }
        ignoring = true
        if streaming { endTurn() }
    }

    private func startStream() {
        streamStarted = true
        send(["realtimeInput": ["activityStart": [String: Any]()]])
        flushAudio()
        if endPending { finishStream() }
    }

    private func flushAudio() {
        guard !pending.isEmpty else { return }
        send(["realtimeInput": ["audio": ["data": pending.base64EncodedString(), "mimeType": "audio/pcm;rate=16000"]]])
        pending = Data()
    }

    private func finishStream() {
        flushAudio()
        send(["realtimeInput": ["activityEnd": [String: Any]()]])
        streaming = false
        endPending = false
        sentAt = Date()
        debugLog("live: press ended, its turn sent")
        let gen = generation, at = sentAt
        DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, gen == self.generation, self.busy, self.sentAt == at else { return }
                debugLog("live: no reply to the press in 20 s, moving on")
                self.busy = false
                self.ignoring = false
            }
        }
    }

    // MARK: Pieces (停顿就说出去)

    /// The piece being said went out as a turn as it was said (the model had nothing to answer).
    private var pieceOpen = false
    /// The piece being said, not sent yet.
    private var pieceBuffer = Data()

    /// A bit of the piece being said (16 kHz mono 16-bit). With the model idle the piece goes out
    /// as it is said, so its reply starts about a second after the pause; while it still answers
    /// an earlier one, the piece waits (audio sent while it speaks is lost). `open`: enough voice
    /// in it to be a sentence (a turn of near silence comes back made up).
    func pieceAudio(_ pcm: Data, open: Bool, config: Config) {
        if config != self.config { close(); self.config = config }
        pieceBuffer.append(pcm)
        if !pieceOpen, open, !busy, queue.isEmpty, ready, socket != nil {
            pieceOpen = true
            busy = true
            current = nil
            firstAudio = false
            heard = ""
            said = ""
            sentAt = nil
            send(["realtimeInput": ["activityStart": [String: Any]()]])
        }
        if pieceOpen, pieceBuffer.count >= 3200 { sendPieceAudio() }
    }

    /// The speaker paused (or let go): the piece is answered now, or once the one before is.
    func pieceEnd(id: Int) {
        guard pieceOpen else {
            if !pieceBuffer.isEmpty, let c = config { add(id: id, pcm: pieceBuffer, config: c) }
            pieceBuffer = Data()
            return
        }
        sendPieceAudio()
        send(["realtimeInput": ["activityEnd": [String: Any]()]])
        pieceOpen = false
        sentAt = Date()
        current = id
        debugLog("live: piece \(id) ended, sent as it was said")
        let gen = generation
        DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, gen == self.generation, self.busy, self.current == id else { return }
                debugLog("live: no reply in 20 s, moving on")
                self.busy = false
                self.pump()
                if self.idle { self.onIdle?() }
            }
        }
    }

    /// The rest of the press had no sentence in it.
    func pieceDrop() { if !pieceOpen { pieceBuffer = Data() } }

    private func sendPieceAudio() {
        guard !pieceBuffer.isEmpty else { return }
        send(["realtimeInput": ["audio": ["data": pieceBuffer.base64EncodedString(), "mimeType": "audio/pcm;rate=16000"]]])
        pieceBuffer = Data()
    }

    /// Listening stopped or the mode went off.
    func stop() {
        queue.removeAll()
        close()
        config = nil
        failures = 0
    }

    // MARK: Session

    private func close() {
        streaming = false
        streamStarted = false
        endPending = false
        pending = Data()
        ignoring = false
        staleTurns = 0
        pieceOpen = false
        pieceBuffer = Data()
        generation += 1
        socket?.cancel(with: .normalClosure, reason: nil)
        socket = nil
        ready = false
        busy = false
    }

    private func connect(_ c: Config) {
        guard var parts = URLComponents(string: "wss://generativelanguage.googleapis.com/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent") else { return }
        parts.queryItems = [URLQueryItem(name: "key", value: c.key)]
        guard let url = parts.url else { return }
        generation += 1
        let gen = generation
        let ws = URLSession.shared.webSocketTask(with: url)
        socket = ws
        ready = false
        ws.resume()
        let from = c.source.map { "from \($0) " } ?? ""
        let instruction = """
        You are a simultaneous interpreter. Translate everything you hear \(from)into \(c.target), \
        speaking only the translation, naturally and without delay. Never answer, comment or add \
        anything; if nothing is said, stay silent.
        """
        send(["setup": [
            "model": "models/\(c.model)",
            "generationConfig": ["responseModalities": ["AUDIO"]],
            "systemInstruction": ["parts": [["text": instruction]]],
            "inputAudioTranscription": [String: Any](),
            "outputAudioTranscription": [String: Any](),
            "realtimeInputConfig": [
                "automaticActivityDetection": ["disabled": true],
                "activityHandling": "NO_INTERRUPTION",
            ] as [String: Any],
        ] as [String: Any]])
        debugLog("live: connecting \(c.model) (\(c.source ?? "auto") → \(c.target))")
        Task { [weak self] in await self?.read(ws, gen: gen) }
    }

    private func send(_ obj: [String: Any]) {
        guard let ws = socket, let data = try? JSONSerialization.data(withJSONObject: obj) else { return }
        ws.send(.string(String(decoding: data, as: UTF8.self))) { error in
            if let error { debugLog("live: send failed: \(error.localizedDescription)") }
        }
    }

    private func read(_ ws: URLSessionWebSocketTask, gen: Int) async {
        while gen == generation {
            let msg: URLSessionWebSocketTask.Message
            do { msg = try await ws.receive() } catch {
                guard gen == generation else { return }
                broke(L("实时语音翻译连接断开了"), detail: error.localizedDescription, code: ws.closeCode.rawValue)
                return
            }
            let data: Data
            switch msg {
            case .string(let s): data = Data(s.utf8)
            case .data(let d): data = d
            @unknown default: continue
            }
            guard gen == generation, let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            handle(root)
        }
    }

    private func handle(_ root: [String: Any]) {
        if root["setupComplete"] != nil {
            ready = true
            failures = 0
            debugLog("live: session ready")
            if streaming, !streamStarted { startStream() } else { pump() }
        }
        if root["goAway"] != nil {
            // The session is about to end: finish this sentence, then open a new one.
            debugLog("live: server ends the session soon")
        }
        guard let content = root["serverContent"] as? [String: Any] else { return }
        if let parts = (content["modelTurn"] as? [String: Any])?["parts"] as? [[String: Any]] {
            for part in parts {
                guard let inline = part["inlineData"] as? [String: Any], let b64 = inline["data"] as? String,
                      let pcm = Data(base64Encoded: b64) else { continue }
                if ignoring || staleTurns > 0 { continue }
                if !firstAudio, let sentAt {
                    firstAudio = true
                    debugLog(String(format: "live: first audio %.2f s after the sentence was sent", Date().timeIntervalSince(sentAt)))
                }
                onAudio?(pcm)
            }
        }
        if let t = (content["inputTranscription"] as? [String: Any])?["text"] as? String { heard += t }
        if let t = (content["outputTranscription"] as? [String: Any])?["text"] as? String {
            said += t
            if !ignoring && staleTurns == 0 { onSaid?(said) }
        }
        if content["turnComplete"] as? Bool == true {
            if staleTurns > 0 {
                staleTurns -= 1
                debugLog("live: an earlier reply ended, thrown away")
                heard = ""; said = ""
                return
            }
            if ignoring { debugLog("live: reply to a dropped press thrown away") } else { onTurn?(heard, said) }
            ignoring = false
            busy = false
            pump()
            if idle { onIdle?() }
        }
    }

    /// The session broke or was refused: say so once, try again after a pause that grows.
    private func broke(_ message: String, detail: String, code: Int) {
        failures += 1
        debugLog("live: session ended (\(detail), close code \(code)), failures \(failures)")
        socket = nil
        ready = false
        busy = false
        pieceOpen = false
        retryAt = Date().addingTimeInterval(min(30, 2 * Double(failures)))
        // 1008 (policy) and 1007 (bad setup) are the key or the model, not the network.
        if failures == 1 || code == 1007 || code == 1008 { onProblem?(message) }
        if !queue.isEmpty {
            DispatchQueue.main.asyncAfter(deadline: .now() + retryAt.timeIntervalSinceNow) { [weak self] in
                MainActor.assumeIsolated { self?.pump() }
            }
        }
    }

    // MARK: Sentences

    private func pump() {
        guard !busy, let c = config, !queue.isEmpty else { return }
        guard socket != nil, ready else {
            if socket == nil, Date() >= retryAt { connect(c) }
            return
        }
        // Everything waiting, as one turn.
        let waiting = queue
        queue.removeAll()
        let s = Sentence(id: waiting.last!.id, pcm: waiting.reduce(Data()) { $0 + $1.pcm }, at: waiting[0].at)
        busy = true
        current = s.id
        firstAudio = false
        heard = ""
        said = ""
        sentAt = Date()
        send(["realtimeInput": ["activityStart": [String: Any]()]])
        // Half a second per message, sent at once: the speaker already said it.
        var at = 0
        while at < s.pcm.count {
            let end = min(s.pcm.count, at + 16000)
            send(["realtimeInput": ["audio": ["data": s.pcm[at..<end].base64EncodedString(), "mimeType": "audio/pcm;rate=16000"]]])
            at = end
        }
        send(["realtimeInput": ["activityEnd": [String: Any]()]])
        debugLog(String(format: "live: %@ sent (%.1f s, %.1f s after it was cut)",
                        waiting.count == 1 ? "sentence \(s.id)" : "\(waiting.count) sentences up to \(s.id)",
                        Double(s.pcm.count) / 32000, Date().timeIntervalSince(s.at)))
        // A turn that never completes must not hold the queue for good.
        let gen = generation, id = s.id
        DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, gen == self.generation, self.busy, self.current == id else { return }
                debugLog("live: no reply in 20 s, moving on")
                self.busy = false
                self.pump()
                if self.idle { self.onIdle?() }
            }
        }
    }

    // MARK: Audio

    /// Some speech in it, not near silence (from which the model makes a sentence up): at least
    /// half a second of 50 ms frames above the speech line.
    nonisolated static func hasSpeech(_ samples: [Float], line: Float = 0.01) -> Bool {
        let frame = 800
        var voiced = 0, i = 0
        while i + frame <= samples.count {
            var sum: Float = 0
            for k in i..<(i + frame) { sum += samples[k] * samples[k] }
            if (sum / Float(frame)).squareRoot() >= line { voiced += 1 }
            i += frame
        }
        return voiced >= 10
    }

    /// Whether what the model said is in `target` (a code): mostly its script, and for a language in
    /// Latin letters, mostly Latin. The talk key never sends a reply that fails this: an interpreter
    /// that repeated your own words would speak them, untranslated, into the call.
    nonisolated static func looksTranslated(_ said: String, into target: String) -> Bool {
        let base = String(target.prefix(while: { $0 != "-" }))
        let letters = said.unicodeScalars.filter { CharacterSet.letters.contains($0) }
        guard letters.count >= 4 else { return false }
        let latin = Double(letters.filter(\.isASCII).count) / Double(letters.count)
        return ReadAloudQueue.latinLanguages.contains(base) ? latin >= 0.7 : ReadAloudQueue.inScript(said, of: target)
    }

    /// Floats as 16-bit little-endian PCM, the shape Gemini Live takes.
    nonisolated static func pcm16(_ samples: [Float]) -> Data {
        var out = Data(capacity: samples.count * 2)
        for s in samples {
            let v = Int16(max(-1, min(1, s)) * 32767).littleEndian
            withUnsafeBytes(of: v) { out.append(contentsOf: $0) }
        }
        return out
    }
}

/// 停顿就说出去: where a press of the talk key pauses between sentences. Fed the press as it is
/// said (16 kHz mono 16-bit); a piece ends after `minVoiced` of voice once `pause` of quiet follows.
/// The quiet line follows the press's own floor, so a noisy room never cuts (the press then goes
/// out whole when the key comes up, as without it). Pure.
struct PauseCutter {
    var minVoiced = 1.2
    var pause = 0.45
    /// Voice since the last cut, in seconds.
    private(set) var voiced = 0.0
    private(set) var quiet = 0.0
    private var floor: Float = 0.003

    mutating func feed(_ pcm: Data) -> Bool {
        let n = pcm.count / 2
        guard n > 0 else { return false }
        let rms = pcm.withUnsafeBytes { raw -> Float in
            let v = raw.bindMemory(to: Int16.self)
            var sum: Float = 0
            for i in 0..<n { let x = Float(Int16(littleEndian: v[i])) / 32768; sum += x * x }
            return (sum / Float(n)).squareRoot()
        }
        let seconds = Double(n) / 16_000
        floor = min(floor, max(rms, 0.0005))
        if rms > max(0.008, floor * 3) { voiced += seconds; quiet = 0 } else { quiet += seconds }
        guard voiced >= minVoiced, quiet >= pause else { return false }
        voiced = 0
        quiet = 0
        return true
    }
}
