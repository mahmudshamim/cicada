import Foundation
import Testing
@testable import Cicada

@Suite struct ReadAloudQueueTests {
    @Test func eachSegmentIsReadOnce() {
        var q = ReadAloudQueue()
        let first = q.offer(id: 1, original: "hello", translation: "হ্যালো", language: "bn")
        #expect(first)
        let taken = q.take()
        #expect(taken?.text == "হ্যালো")
        // Refinement or a join sends the same segment again: already read.
        let again = q.offer(id: 1, original: "hello there", translation: "হ্যালো সবাই", language: "bn")
        #expect(!again)
        let none = q.take()
        #expect(none == nil)
    }

    @Test func aWaitingLineTakesItsLongerTranslation() {
        var q = ReadAloudQueue()
        q.offer(id: 1, original: "a", translation: "এক", language: "bn")
        q.offer(id: 1, original: "a b", translation: "এক দুই", language: "bn")
        #expect(q.waiting.map(\.text) == ["এক দুই"])
    }

    @Test func aLineAlreadyInMyLanguageIsNotRead() {
        var q = ReadAloudQueue()
        let same = q.offer(id: 1, original: "OK, thanks!", translation: "ok thanks", language: "en")
        let empty = q.offer(id: 2, original: "hi", translation: " … ", language: "bn")
        let unknown = q.offer(id: 3, original: nil, translation: "ধন্যবাদ", language: "bn")
        #expect(!same)
        #expect(!empty)
        #expect(unknown)
    }

    @Test func fallingBehindDropsTheOldestLines() {
        var q = ReadAloudQueue()
        for id in 1...5 { q.offer(id: id, original: "\(id)", translation: "line \(id)", language: "en") }
        #expect(q.waiting.map(\.id) == [4, 5])
    }
}

@Suite struct ReplayLevelTests {
    /// Lowering under a reading glides (no click) and lands on the target in under a quarter second.
    @Test func lowersSmoothlyToTheTarget() {
        let level = ReplayLevel()
        level.target = 0.2
        let gains = UnsafeMutablePointer<Float>.allocate(capacity: 12_000)
        defer { gains.deallocate() }
        level.ramp(into: gains, count: 12_000, rate: 48_000)
        #expect(gains[0] < 1 && gains[0] > 0.99)
        // Full scale per 0.25 s: half way down after 6000 samples, at 0.2 by 9600.
        #expect(abs(gains[5_999] - 0.5) < 0.01)
        #expect(gains[9_700] == 0.2)
        #expect(gains[11_999] == 0.2)
        // The next buffer carries on from where this one ended.
        level.ramp(into: gains, count: 10, rate: 48_000)
        #expect(gains[0] == 0.2)
    }

    @Test func targetStaysBetweenSilentAndAsItWas() {
        let level = ReplayLevel()
        level.target = 3
        #expect(level.target == 1)
        level.target = -1
        #expect(level.target == 0)
    }
}

@Suite struct ReadAloudScriptTests {
    /// A line the translator handed back in English is not read in a Bengali voice.
    @Test func englishIsNotReadAsBengali() {
        var q = ReadAloudQueue()
        let english = q.offer(id: 1, original: "Ok so where are we on the log", translation: "Okay, so where are we on the launch?", language: "bn")
        let bengali = q.offer(id: 2, original: "Great.", translation: "দারুণ।", language: "bn")
        #expect(!english)
        #expect(bengali)
    }

    @Test func namesAndNumbersInLatinStillCount() {
        #expect(ReadAloudQueue.inScript("আমরা ৩ মার্চ Cicada শিপ করব", of: "bn"))
        #expect(ReadAloudQueue.inScript("Vamos fechar o plano", of: "pt"))
        #expect(!ReadAloudQueue.inScript("Let's lock that in", of: "zh-CN"))
    }
}

@Suite struct ReadAloudPaceTests {
    private let t0 = Date(timeIntervalSinceReferenceDate: 0)

    /// Falling behind a fast speaker: a line left waiting too long is passed over for a newer one.
    @Test func staleLinesAreSkippedWhenANewerOneWaits() {
        var q = ReadAloudQueue()
        q.offer(id: 1, original: "a", translation: "এক", language: "bn", at: t0)
        q.offer(id: 2, original: "b", translation: "দুই", language: "bn", at: t0 + 9)
        #expect(q.take(at: t0 + 12)?.id == 2)
        // The newest is read however old it is: there is nothing newer to hear instead.
        q.offer(id: 3, original: "c", translation: "তিন", language: "bn", at: t0 + 13)
        #expect(q.take(at: t0 + 40)?.id == 3)
    }

    @Test func linesWaitingSpeedTheReadingUp() {
        #expect(ReadAloudQueue.catchUp(waiting: 0) == 1)
        #expect(ReadAloudQueue.catchUp(waiting: 1) > 1)
        #expect(ReadAloudQueue.catchUp(waiting: 3) <= 1.5)
    }
}

@Suite struct LiveInterpreterTests {
    /// Near silence is never sent: from it the model made a sentence up ("what is the serial number?").
    @Test func silenceIsNotASentence() {
        let quiet = [Float](repeating: 0.001, count: 16000 * 2)
        var speech = quiet
        for i in 0..<(16000) { speech[i] = 0.2 * sin(Float(i) * 0.05) }
        #expect(!LiveInterpreter.hasSpeech(quiet))
        #expect(LiveInterpreter.hasSpeech(speech))
    }

    @Test func floatsBecome16BitPCM() {
        let pcm = LiveInterpreter.pcm16([0, 1, -1, 2])
        #expect(pcm.count == 8)
        let values = pcm.withUnsafeBytes { Array($0.bindMemory(to: Int16.self)).map { Int16(littleEndian: $0) } }
        #expect(values == [0, 32767, -32767, 32767])
    }
}

@Suite struct LiveTranslatedTests {
    /// The talk key sends a live reply only once it is plainly in the target language.
    @Test func onlyATranslationGoesOut() {
        #expect(LiveInterpreter.looksTranslated("Thank you for coming today.", into: "en"))
        #expect(!LiveInterpreter.looksTranslated("আজকে মিটিংয়ে আসার জন্য ধন্যবাদ", into: "en"))
        #expect(LiveInterpreter.looksTranslated("আজকে মিটিংয়ে আসার জন্য ধন্যবাদ", into: "bn"))
        #expect(!LiveInterpreter.looksTranslated("Thank you for coming today.", into: "bn"))
        #expect(!LiveInterpreter.looksTranslated("Hi", into: "en"))
    }
}

@Suite struct PauseCutterTests {
    /// `seconds` of 16 kHz audio at `level` (0 for silence), fed in tenths of a second.
    private func feed(_ c: inout PauseCutter, seconds: Double, level: Double) -> Int {
        var cuts = 0
        for _ in 0..<Int((seconds * 10).rounded()) {
            var d = Data()
            for i in 0..<1600 {
                let v = Int16(level * 32767 * sin(Double(i) * 0.3))
                withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) }
            }
            if c.feed(d) { cuts += 1 }
        }
        return cuts
    }

    @Test func cutsAtAPauseAfterASentence() {
        var c = PauseCutter()
        #expect(feed(&c, seconds: 0.3, level: 0) == 0)
        #expect(feed(&c, seconds: 2, level: 0.2) == 0)
        #expect(feed(&c, seconds: 0.6, level: 0) == 1)
        #expect(c.voiced == 0)
    }

    @Test func aShortWordOrBreathIsNotAPiece() {
        var c = PauseCutter()
        #expect(feed(&c, seconds: 0.5, level: 0.2) == 0)
        #expect(feed(&c, seconds: 1, level: 0) == 0)
    }

    @Test func aBriefGapMidSentenceDoesNotCut() {
        var c = PauseCutter()
        #expect(feed(&c, seconds: 1.5, level: 0.2) == 0)
        #expect(feed(&c, seconds: 0.2, level: 0) == 0)
        #expect(feed(&c, seconds: 1, level: 0.2) == 0)
    }

    @Test func aNoisyRoomNeverCuts() {
        var c = PauseCutter()
        #expect(feed(&c, seconds: 2, level: 0.2) == 0)
        #expect(feed(&c, seconds: 1, level: 0.05) == 0)
    }
}
