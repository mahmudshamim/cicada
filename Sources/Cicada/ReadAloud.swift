import AVFoundation
import Foundation

/// Which finished translations get read, in what order. Pure, so it's tested.
///
/// A segment is read once: refinement and joins hand the same id back with a longer translation,
/// which replaces the queued one while it waits but is dropped once that one has been read. A
/// line already in my language (the translation is the original) is never read. When reading
/// falls behind the meeting, the oldest waiting lines go: hearing what is said now matters more.
struct ReadAloudQueue {
    struct Line: Equatable {
        let id: Int
        var text: String
        let language: String
        var offeredAt = Date.distantPast
    }

    /// A waiting line older than this is passed over when a newer one waits too: by then the
    /// meeting has moved on, and hearing what is said now matters more.
    static let stale: TimeInterval = 10

    /// How much faster to read when lines wait behind the one starting: none, one, two or more.
    /// Faster than 1.5× gets hard to follow. A 230-words-a-minute clip ended 8 s ahead of the
    /// reading at 1.2 / 1.4.
    static func catchUp(waiting: Int) -> Float {
        switch waiting {
        case 0: 1
        case 1: 1.25
        default: 1.5
        }
    }

    /// Lines waiting besides the one being read. Two is ~10 s of speech at the Mac's voice rate.
    static let backlog = 2

    private(set) var waiting: [Line] = []
    private var taken: Set<Int> = []
    private var takenOrder: [Int] = []

    /// Returns false when the line is not read (seen already, empty, or untranslated).
    @discardableResult
    mutating func offer(id: Int, original: String?, translation: String, language: String, at now: Date = Date()) -> Bool {
        let text = translation.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.contains(where: { $0.isLetter || $0.isNumber }), !taken.contains(id) else { return false }
        if let original, Self.same(original, text) { return false }
        // A translator that gave up returns English: the Bengali voice would read it as nonsense.
        if !Self.inScript(text, of: language) { return false }
        if let i = waiting.firstIndex(where: { $0.id == id }) {
            waiting[i].text = text
            return true
        }
        waiting.append(Line(id: id, text: text, language: language, offeredAt: now))
        if waiting.count > Self.backlog { waiting.removeFirst(waiting.count - Self.backlog) }
        return true
    }

    /// The next line to read; its id is never read again.
    mutating func take(at now: Date = Date()) -> Line? {
        // Too old with a newer one waiting: skip ahead (the newest is always kept).
        while waiting.count > 1, now.timeIntervalSince(waiting[0].offeredAt) > Self.stale {
            remember(waiting.removeFirst().id)
        }
        guard !waiting.isEmpty else { return nil }
        let line = waiting.removeFirst()
        remember(line.id)
        return line
    }

    private mutating func remember(_ id: Int) {
        taken.insert(id)
        takenOrder.append(id)
        // Ids only grow: the last few hundred are all a late refinement can name.
        if takenOrder.count > 300 { taken.remove(takenOrder.removeFirst()) }
    }

    mutating func clear() { waiting.removeAll() }

    /// Languages written in Latin letters; any other target's line should be mostly in its own script.
    static let latinLanguages: Set<String> = ["en", "es", "fr", "de", "pt", "it", "nl", "sv", "da", "no", "nb",
        "fi", "pl", "cs", "sk", "sl", "hr", "ro", "hu", "tr", "id", "ms", "vi", "sw", "tl", "ca", "eu", "gl",
        "et", "lv", "lt", "sq", "af", "cy", "ga", "is", "mt", "uz", "az"]

    /// Whether `text` is written the way `language` is: always for a Latin-script language; for
    /// another (বাংলা, हिन्दी, 中文…), at most 60 % of its letters Latin (names and numbers stay Latin).
    static func inScript(_ text: String, of language: String) -> Bool {
        let base = String(language.prefix(while: { $0 != "-" }))
        guard !latinLanguages.contains(base) else { return true }
        let letters = text.unicodeScalars.filter { CharacterSet.letters.contains($0) }
        guard !letters.isEmpty else { return true }
        let latin = letters.filter { $0.isASCII }.count
        return Double(latin) / Double(letters.count) <= 0.6
    }

    /// The same words, whatever the case, spaces and punctuation: the translator gave the line back.
    static func same(_ a: String, _ b: String) -> Bool {
        func key(_ s: String) -> String { String(s.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }) }
        let k = key(a)
        return !k.isEmpty && k == key(b)
    }
}

/// 读出译文: reads the other side's translated lines aloud on the default output, so you hear the
/// meeting in your language. UI-free; the app decides which lines come here (never the room mic's:
/// it would hear the voice again) and pauses it while the talk key is held.
///
/// The Mac's voice is rendered to buffers and played by this process's own engine: the system
/// audio tap excludes Cicada's process, so what is read is never heard back as the meeting.
@MainActor
final class ReadAloud {
    private var queue = ReadAloudQueue()
    private let synth = AVSpeechSynthesizer()
    private var engine: AVAudioEngine?
    private let player = AVAudioPlayerNode()
    /// Speeds a line up without raising the voice: `speed` times the catch-up for what waits.
    private let pace = AVAudioUnitTimePitch()
    /// The chosen pace (设置 › 语言 › 读的速度): 1 normal, faster above.
    var speed: () -> Float = { 1 }
    private var connected: AVAudioFormat?
    private var reading = false
    private(set) var paused = false
    /// Bumped by `stop`: a line rendered before it is not played after it.
    private var generation = 0

    /// The voice chosen for a language in settings (a Mac voice's identifier), if any.
    var chosenVoice: ((String) -> String?)?
    /// The AI service's voice for a language, as 24 kHz mono 16-bit PCM, when the service has one
    /// (Gemini's speak every language). Only for a language the Mac has no voice for: it costs.
    var aiVoice: ((String) -> ((String) -> AsyncThrowingStream<Data, Error>)?)?
    /// The user chose the AI service's voice for every line (natural, but it costs); the Mac's
    /// voice is still the fallback when the service has none for the language.
    var prefersAI: () -> Bool = { false }
    /// True when a line starts sounding, false once nothing more is waiting (or it pauses or
    /// stops): the app lowers the original meanwhile. Not between two queued lines, so the
    /// original doesn't pump up in the gap.
    var onSpeaking: ((Bool) -> Void)?
    private var speaking = false {
        didSet { if speaking != oldValue { onSpeaking?(speaking) } }
    }
    private var deviceChange: NSObjectProtocol?

    func add(id: Int, original: String?, translation: String, language: String) {
        guard queue.offer(id: id, original: original, translation: translation, language: language) else { return }
        // A line arriving while one is read speeds that one up too: the meeting is ahead.
        if reading { updatePace() }
        next()
    }

    /// The chosen pace times the catch-up for the lines waiting now, at most 1.6×.
    private func updatePace() {
        let rate = min(1.6, speed() * ReadAloudQueue.catchUp(waiting: queue.waiting.count))
        if pace.rate != rate {
            pace.rate = rate
            debugLog(String(format: "read aloud: pace %.2f× (%d waiting)", rate, queue.waiting.count))
        }
    }

    // MARK: 实时语音翻译's voice

    /// Seconds of streamed speech scheduled and not yet heard.
    private var streamQueued: Double = 0
    private static let liveFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 24000, channels: 1, interleaved: false)!

    /// A chunk of spoken translation from `LiveInterpreter` (24 kHz mono 16-bit PCM), played as it
    /// arrives on the same output, lowering the original the same way. Falling behind speeds it up.
    func playLive(_ pcm: Data) {
        let frames = pcm.count / 2
        guard frames > 0, let buf = AVAudioPCMBuffer(pcmFormat: Self.liveFormat, frameCapacity: AVAudioFrameCount(frames)),
              start(format: Self.liveFormat) else { return }
        buf.frameLength = AVAudioFrameCount(frames)
        pcm.withUnsafeBytes { raw in
            let src = raw.bindMemory(to: Int16.self)
            let dst = buf.floatChannelData![0]
            for i in 0..<frames { dst[i] = Float(Int16(littleEndian: src[i])) / 32768 }
        }
        let seconds = Double(frames) / 24000
        streamQueued += seconds
        let gen = generation
        player.scheduleBuffer(buf) { [weak self] in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, gen == self.generation else { return }
                    self.streamQueued = max(0, self.streamQueued - seconds)
                    if self.streamQueued < 0.05 { self.speaking = false }
                    self.paceLive()
                }
            }
        }
        if !paused { player.play(); speaking = true }
        paceLive()
    }

    /// More than a sentence behind: play faster, as the reading does. Two lines each way, so the
    /// pace doesn't flip at every chunk around one (it did, between 1× and 1.25× at 4 s).
    private var liveCatchUp: Float = 1
    private func paceLive() {
        switch liveCatchUp {
        case 1 where streamQueued > 4.5: liveCatchUp = 1.25
        case 1.25 where streamQueued > 9: liveCatchUp = 1.5
        case 1.25 where streamQueued < 2.5: liveCatchUp = 1
        case 1.5 where streamQueued < 5: liveCatchUp = 1.25
        default: break
        }
        let rate = min(1.6, speed() * liveCatchUp)
        if pace.rate != rate {
            pace.rate = rate
            debugLog(String(format: "read aloud: live pace %.2f× (%.1f s queued)", rate, streamQueued))
        }
    }

    /// While the talk key is held: the line being read waits where it is, and resumes after.
    func setPaused(_ on: Bool) {
        guard on != paused else { return }
        paused = on
        if on {
            player.pause()
            speaking = false
        } else {
            if reading || streamQueued > 0 { player.play(); speaking = true }
            next()
        }
    }

    /// Listening stopped or the switch went off: nothing more is read.
    func stop() {
        generation += 1
        queue.clear()
        player.stop()
        engine?.stop()
        // The player joins the next engine: it may belong to one at a time.
        engine.map { $0.detach(player); $0.detach(pace) }
        engine = nil
        if let deviceChange { NotificationCenter.default.removeObserver(deviceChange) }
        deviceChange = nil
        connected = nil
        reading = false
        paused = false
        speaking = false
        streamQueued = 0
    }

    private func next() {
        guard !reading, !paused else { return }
        guard let line = queue.take() else { speaking = false; return }
        reading = true
        let gen = generation
        Task { [weak self] in
            guard let self else { return }
            await self.read(line)
            guard gen == self.generation else { return }
            self.reading = false
            self.next()
        }
    }

    private func read(_ line: ReadAloudQueue.Line) async {
        let gen = generation
        let buffers: [AVAudioPCMBuffer]
        var voiceName = "AI voice"
        let ai = aiVoice?(line.language)
        let mac = Self.voice(for: line.language, identifier: chosenVoice?(line.language))
        if prefersAI() || mac == nil, let make = ai {
            buffers = await Self.collect(make(line.text))
            // The service failed: the Mac's voice still reads the line.
            if buffers.isEmpty, let mac { await readMac(line, mac); return }
        } else if let voice = mac {
            let u = AVSpeechUtterance(string: line.text)
            u.voice = voice
            voiceName = voice.name
            buffers = await SpeechWriter.write(u, with: synth)
        } else {
            // No voice for the language here (Urdu, Marathi…): another language's voice would only mangle it.
            debugLog("read aloud: no voice for \(line.language) on this Mac, line skipped")
            return
        }
        guard gen == generation, await play(buffers) else { return }
        debugLog("read aloud: \(line.text.count) chars in \(line.language) (\(voiceName))")
    }

    /// Plays a line and returns once it has been heard (or `stop` emptied the player).
    @discardableResult
    private func play(_ buffers: [AVAudioPCMBuffer]) async -> Bool {
        guard let first = buffers.first, start(format: first.format) else { return false }
        updatePace()
        let last = buffers[buffers.count - 1]
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            for b in buffers.dropLast() { player.scheduleBuffer(b, completionHandler: nil) }
            // Fires once played, or at once when `stop` empties the player.
            player.scheduleBuffer(last, completionCallbackType: .dataPlayedBack) { _ in cont.resume() }
            if !paused { player.play(); speaking = true }
        }
        return true
    }

    /// The engine on the default output, rebuilt when it stopped (headphones plugged in or out stop it).
    private func start(format: AVAudioFormat) -> Bool {
        let engine = self.engine ?? {
            let e = AVAudioEngine()
            e.attach(player)
            e.attach(pace)
            self.engine = e
            // The output changed (headphones in or out): the engine stopped, and the line being
            // read would wait forever. Stopping the player ends it; the next line starts it again.
            deviceChange = NotificationCenter.default.addObserver(
                forName: .AVAudioEngineConfigurationChange, object: e, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    debugLog("read aloud: output changed")
                    self.player.stop()
                    self.connected = nil
                }
            }
            return e
        }()
        if connected != format {
            if engine.isRunning { engine.stop() }
            engine.connect(player, to: pace, format: format)
            engine.connect(pace, to: engine.mainMixerNode, format: format)
            connected = format
        }
        if !engine.isRunning {
            do { try engine.start() } catch {
                debugLog("read aloud: output failed: \(error)")
                return false
            }
        }
        return true
    }

    private func readMac(_ line: ReadAloudQueue.Line, _ voice: AVSpeechSynthesisVoice) async {
        let gen = generation
        let u = AVSpeechUtterance(string: line.text)
        u.voice = voice
        let buffers = await SpeechWriter.write(u, with: synth)
        guard gen == generation, !buffers.isEmpty else { return }
        await play(buffers)
        debugLog("read aloud: \(line.text.count) chars in \(line.language) (\(voice.name), AI voice failed)")
    }

    private static let streamFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 24000, channels: 1, interleaved: false)!

    /// A whole line of the AI voice as one buffer (it is short; nothing plays until it is all here).
    private static func collect(_ stream: AsyncThrowingStream<Data, Error>) async -> [AVAudioPCMBuffer] {
        var bytes = Data()
        do { for try await chunk in stream { bytes.append(chunk) } } catch {
            debugLog("read aloud: AI voice failed: \(error)")
        }
        let frames = bytes.count / 2
        guard frames > 0, let buf = AVAudioPCMBuffer(pcmFormat: streamFormat, frameCapacity: AVAudioFrameCount(frames)) else { return [] }
        buf.frameLength = AVAudioFrameCount(frames)
        bytes.withUnsafeBytes { raw in
            let src = raw.bindMemory(to: Int16.self)
            let dst = buf.floatChannelData![0]
            for i in 0..<frames { dst[i] = Float(Int16(littleEndian: src[i])) / 32768 }
        }
        return [buf]
    }

    static func hasVoice(for code: String) -> Bool { voice(for: code, identifier: nil) != nil }

    /// The voice chosen in settings, else the Mac's best for the language (no novelty voices).
    static func voice(for code: String, identifier: String?) -> AVSpeechSynthesisVoice? {
        if let identifier, let v = AVSpeechSynthesisVoice(identifier: identifier) { return v }
        // Chinese by script; Cantonese is the Mac's Hong Kong voice; others by language code exactly
        // ("ta" must not take "tr-TR").
        let full = code.hasPrefix("zh-TW") ? "zh-TW" : code.hasPrefix("zh") ? "zh-CN" : code == "yue" ? "zh-HK" : nil
        let key = VoiceCatalog.key(for: code)
        return AVSpeechSynthesisVoice.speechVoices()
            .filter { v in
                let matches = full.map { v.language.hasPrefix($0) } ?? (v.language.split(separator: "-").first.map(String.init) == key)
                return matches && !v.voiceTraits.contains(.isNoveltyVoice) && !v.voiceTraits.contains(.isPersonalVoice)
            }
            .max { $0.quality.rawValue < $1.quality.rawValue }
    }
}
