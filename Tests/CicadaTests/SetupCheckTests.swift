import Foundation
import Testing
@testable import Cicada

@Suite struct SetupCheckTests {
    @Test func hearingNeedsSystemAudioAndReadAloudWithAVoice() {
        var c = SetupCheck()
        #expect(c.items == [.systemAudio, .readAloud, .aiKey])
        #expect(c.missing == [.systemAudio, .readAloud])
        c.systemAudio = true; c.readAloud = true
        // Reading on, but no voice for the language yet.
        #expect(c.missing == [.voice])
        c.voice = true
        #expect(c.ready)
    }

    @Test func interpretingAddsWhatBeingHeardNeeds() {
        var c = SetupCheck(systemAudio: true, readAloud: true, voice: true, speaking: true)
        #expect(c.missing == [.virtualMic, .mic, .talkKey, .speechModel])
        c.virtualMic = true; c.mic = true; c.talkKey = true; c.speechModel = true
        #expect(c.ready)
    }

    /// An AI service makes translation better; a call works without one.
    @Test func theAIServiceIsOptional() {
        let c = SetupCheck(systemAudio: true, readAloud: true, voice: true)
        #expect(!c.done(.aiKey))
        #expect(c.ready)
    }
}

@Suite struct SetupProgressTests {
    @Test func progressCountsOnlyWhatACallNeeds() {
        var c = SetupCheck()
        #expect(c.progress == 0)
        c.systemAudio = true
        #expect(c.progress == 0.5)        // systemAudio, readAloud
        c.readAloud = true
        #expect(abs(c.progress - 2.0 / 3) < 0.001)  // + the voice it now needs
        c.voice = true
        #expect(c.progress == 1)          // no AI service: still 100 %
    }
}

@Suite struct TalkLatchTests {
    private let t0 = Date(timeIntervalSinceReferenceDate: 0)

    /// Held: speaks until let go, as always.
    @Test func holdingSendsOnRelease() {
        var l = TalkLatch()
        #expect(l.down(at: t0) == .begin)
        #expect(l.up(at: t0 + 2) == .end)
        #expect(!l.latched)
    }

    /// Tapped: stays on with hands free; the next tap sends it.
    @Test func tapStaysOnUntilTheNextTap() {
        var l = TalkLatch()
        #expect(l.down(at: t0) == .begin)
        #expect(l.up(at: t0 + 0.2) == .none)
        #expect(l.latched)
        #expect(l.down(at: t0 + 6) == .none)
        #expect(l.up(at: t0 + 6.1) == .end)
        #expect(!l.latched)
        // And the press after that starts afresh.
        #expect(l.down(at: t0 + 10) == .begin)
    }

    @Test func resetForgetsATap() {
        var l = TalkLatch()
        _ = l.down(at: t0); _ = l.up(at: t0 + 0.1)
        l.reset()
        #expect(!l.latched)
        #expect(l.down(at: t0 + 1) == .begin)
    }
}

@Suite struct CustomModelTests {
    /// Gemini's OpenAI-compatible list: "models/…" ids, and image, speech and embedding models among them.
    @Test func geminiListGivesBareNamesAndAFlashToStartWith() throws {
        let json = """
        {"object":"list","data":[{"id":"models/embedding-001"},{"id":"models/gemini-x-flash-lite"},
        {"id":"models/gemini-x-flash-image"},{"id":"models/gemini-x-flash"},{"id":"models/gemini-x-pro"}]}
        """
        let catalog = AIConfig.textModels(fromCatalog: Data(json.utf8), recommended: [])
        #expect(catalog.contains("gemini-x-flash"))
        #expect(!catalog.contains { $0.hasPrefix("models/") })
        #expect(AIConfig.firstChoice(catalog) == "gemini-x-flash")
        // The maker's alias wins when listed.
        #expect(AIConfig.firstChoice(catalog + ["gemini-flash-lite-latest"]) == "gemini-flash-lite-latest")
        #expect(AICheck.listedModels(Data(json.utf8))?.contains("gemini-x-pro") == true)
    }
}

@Suite struct ProviderTests {
    @Test func keysSayWhoseTheyAre() {
        #expect(AICheck.owner(ofKey: "sk-ant-api03-abc")?.service == .anthropic)
        #expect(AICheck.owner(ofKey: "AIzaSyExample")?.service == .gemini)
        #expect(AICheck.owner(ofKey: "AQ.Ab8RN6Example")?.service == .gemini)
        #expect(AICheck.owner(ofKey: "sk-or-v1-x")?.service == .openrouter)
    }

    /// The chat LingClient builds, as Claude's Messages API takes it: system apart, no JSON mode,
    /// no temperature, thinking off only where the model allows it.
    @Test func chatBecomesAMessagesRequest() {
        let chat: [String: Any] = ["model": "claude-haiku-5-5", "max_tokens": 120, "temperature": 0.2,
                                   "response_format": ["type": "json_object"],
                                   "messages": [["role": "system", "content": "Translate."], ["role": "user", "content": "Hi"]]]
        let body = LingClient.anthropicBody(chat)
        #expect(body["system"] as? String == "Translate.")
        #expect((body["messages"] as? [[String: Any]])?.count == 1)
        #expect(body["max_tokens"] as? Int == 120)
        #expect(body["temperature"] == nil && body["response_format"] == nil)
        #expect((body["thinking"] as? [String: Any])?["type"] as? String == "disabled")
        var opus = chat; opus["model"] = "claude-opus-5-5"
        let o = LingClient.anthropicBody(opus)
        #expect(o["thinking"] == nil)
        #expect((o["output_config"] as? [String: Any])?["effort"] as? String == "low")
    }

    @Test func messagesReplyReadsAsAChat() throws {
        let reply: [String: Any] = ["content": [["type": "text", "text": "হ্যালো"]], "stop_reason": "end_turn",
                                    "usage": ["input_tokens": 12, "output_tokens": 3]]
        let root = try LingClient.chatShape(fromAnthropic: reply)
        let choice = (root["choices"] as? [[String: Any]])?.first
        #expect((choice?["message"] as? [String: Any])?["content"] as? String == "হ্যালো")
        #expect(choice?["finish_reason"] as? String == "stop")
        #expect(throws: LingClient.Failure.self) { try LingClient.chatShape(fromAnthropic: ["stop_reason": "refusal", "content": []]) }
    }
}
