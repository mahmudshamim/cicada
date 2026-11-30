import Foundation

/// The AI services the app can use. Ling is the reference (everything works, prompts are tuned on
/// it); the others are OpenAI-compatible and cover text, and some of them voices. Only Ling clones
/// the user's voice and hears audio (Ming), so with any other service speak-back hears on this Mac
/// and translates the text.
///
/// Recommended models come first in every menu and are the defaults: good enough, then cheapest,
/// Chinese first, no reasoning (measured 2026-11: OpenRouter / ZenMux catalogs, Artificial Analysis
/// TTS arena). `inclusionai/ling-*` is Ling itself on the aggregators, so the prompts carry over.
struct AIProvider: Identifiable, Equatable {
    enum Kind: String, CaseIterable, Identifiable {
        case ling, openrouter, zenmux, openai, gemini, anthropic, custom
        var id: String { rawValue }
    }

    struct Model: Equatable {
        let id: String
        /// Why it is recommended, a short UI line.
        let note: String
    }

    let id: Kind
    let name: String
    /// nil for `custom`: the user's address.
    let base: URL?
    /// Where to create a key.
    let site: URL?
    let textModels: [Model]
    /// Empty: this service has no voices here, the room hears the Mac's.
    let voiceModels: [Model]
    /// Voices of `voiceModels` (all Gemini TTS: the same names in every language).
    let voices: [CloudVoice]
    let clones: Bool
    let hearsAudio: Bool
    /// Ling's account allows ~2 requests per second across every model; the aggregators allow far more.
    let spacing: TimeInterval

    var hasVoices: Bool { !voiceModels.isEmpty }

    static let ling = AIProvider(
        id: .ling, name: "Ling", base: URL(string: "https://api.ant-ling.com/v1/"),
        site: URL(string: "https://chat.ant-ling.com/platform/api"),
        textModels: [Model(id: "Ling-3.1-flash", note: L("更准")), Model(id: "Ling-3.0-flash", note: L("更快、更省"))],
        voiceModels: [Model(id: "Ming-3.0-tts-0.5B", note: "")], voices: [],
        clones: true, hearsAudio: true, spacing: 0.6)

    static let gemini: [CloudVoice] = [
        CloudVoice(id: "Kore", gender: L("女")), CloudVoice(id: "Aoede", gender: L("女")),
        CloudVoice(id: "Charon", gender: L("男")), CloudVoice(id: "Puck", gender: L("男")),
    ]

    static let openrouter = AIProvider(
        id: .openrouter, name: "OpenRouter", base: URL(string: "https://openrouter.ai/api/v1/"),
        site: URL(string: "https://openrouter.ai/settings/keys"),
        textModels: [Model(id: "inclusionai/ling-3.1-flash", note: L("和 Ling 同款")),
                     Model(id: "qwen/qwen3.8-flash", note: L("中文好"))],
        voiceModels: [Model(id: "google/gemini-3.8-flash-tts", note: L("效果和价格最均衡")),
                      Model(id: "google/gemini-3.8-flash-lite-tts", note: L("更省"))],
        voices: gemini, clones: false, hearsAudio: false, spacing: 0.1)

    static let zenmux = AIProvider(
        id: .zenmux, name: "ZenMux", base: URL(string: "https://zenmux.ai/api/v1/"),
        site: URL(string: "https://zenmux.ai/settings/keys"),
        textModels: [Model(id: "inclusionai/ling-3.0-flash", note: L("和 Ling 同款")),
                     Model(id: "qwen/qwen3.8-flash", note: L("中文好"))],
        voiceModels: [Model(id: "google/gemini-3.8-flash-tts", note: L("效果和价格最均衡")),
                      Model(id: "google/gemini-3.8-flash-lite-tts", note: L("更省"))],
        voices: gemini, clones: false, hearsAudio: false, spacing: 0.1)

    /// No voices: `/audio/speech` models shut down 2027-01-06 and their successor is Realtime-only.
    static let openai = AIProvider(
        id: .openai, name: "OpenAI", base: URL(string: "https://api.openai.com/v1/"),
        site: URL(string: "https://platform.openai.com/api-keys"),
        textModels: [Model(id: "gpt-5.4-nano", note: L("够用、更省"))],
        voiceModels: [], voices: [], clones: false, hearsAudio: false, spacing: 0.1)

    /// Google's Gemini through its OpenAI-compatible endpoint (a free AI Studio key works). The
    /// "-latest" aliases follow Google's renames; on the free tier the full Flash was often busy
    /// (503) or slow, Flash-Lite answered a sentence in about 1.5 s (measured 2026-11).
    static let google = AIProvider(
        id: .gemini, name: "Gemini", base: URL(string: "https://generativelanguage.googleapis.com/v1beta/openai/"),
        site: URL(string: "https://aistudio.google.com/apikey"),
        textModels: [Model(id: "gemini-flash-lite-latest", note: L("快，免费额度够用")),
                     Model(id: "gemini-flash-latest", note: L("更准，可能较慢"))],
        voiceModels: [], voices: [], clones: false, hearsAudio: false, spacing: 0.1)

    /// Anthropic's Claude through its own Messages API (`LingClient` converts the chat it sends).
    static let anthropic = AIProvider(
        id: .anthropic, name: "Claude", base: URL(string: "https://api.anthropic.com/v1/"),
        site: URL(string: "https://console.anthropic.com/settings/keys"),
        textModels: [Model(id: "claude-opus-5-5", note: L("最准")),
                     Model(id: "claude-sonnet-5-5", note: L("更快")),
                     Model(id: "claude-haiku-5-5", note: L("最快、最省"))],
        voiceModels: [], voices: [], clones: false, hearsAudio: false, spacing: 0.1)

    /// Any OpenAI-compatible address (a company gateway, Ollama, LM Studio…). Voices only when the
    /// user names a speech model; plain standard requests, none of Ling's workarounds.
    static let custom = AIProvider(
        id: .custom, name: L("自定义服务"), base: nil, site: nil,
        textModels: [], voiceModels: [], voices: [], clones: false, hearsAudio: false, spacing: 0.1)

    static let all: [AIProvider] = [.ling, .openrouter, .zenmux, .openai, .google, .anthropic, .custom]

    static func named(_ raw: String) -> AIProvider { all.first { $0.id.rawValue == raw } ?? .ling }

    /// http only on this Mac or the local network (Ollama, LM Studio, a GPU box at home or work, a
    /// Tailscale address); anything else must be https.
    static func customBase(_ raw: String) -> URL? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        if !s.contains("://") { s = (isNearby(s) ? "http://" : "https://") + s }
        if !s.hasSuffix("/") { s += "/" }
        guard let url = URL(string: s), let host = url.host, !host.isEmpty else { return nil }
        if url.scheme == "https" { return url }
        return url.scheme == "http" && isNearby(host) ? url : nil
    }

    /// This Mac: a key isn't needed.
    static func isLocal(_ hostOrURL: String) -> Bool {
        ["localhost", "127.0.0.1", "::1"].contains(host(of: hostOrURL))
    }

    /// This Mac or the local network: plain http is allowed and a key isn't needed. Private IPv4
    /// (10/8, 172.16/12, 192.168/16), link-local, Tailscale's 100.64/10, IPv6 unique and link-local
    /// addresses, and `.local` names.
    static func isNearby(_ hostOrURL: String) -> Bool {
        let h = host(of: hostOrURL).lowercased()
        if isLocal(h) || h.hasSuffix(".local") { return true }
        let parts = h.split(separator: ".").compactMap { Int($0) }
        if parts.count == 4, h.split(separator: ".").count == 4, parts.allSatisfy({ (0...255).contains($0) }) {
            switch (parts[0], parts[1]) {
            case (10, _), (192, 168), (169, 254): return true
            case (172, 16...31), (100, 64...127): return true
            default: return false
            }
        }
        if h.contains(":") { return h.hasPrefix("fc") || h.hasPrefix("fd") || h.hasPrefix("fe80") }
        return false
    }

    private static func host(of hostOrURL: String) -> String {
        let s = hostOrURL.trimmingCharacters(in: .whitespaces)
        let url = URL(string: s.contains("://") ? s : "http://" + s)
        return (url?.host ?? s).trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
    }
}

/// A built-in voice of a cloud speech model.
struct CloudVoice: Equatable {
    let id: String
    /// "女" / "男", localized.
    let gender: String
}

/// What one call needs to know about the service in use, resolved from settings each time.
struct AIConfig: Equatable {
    var provider: AIProvider
    /// nil: a custom service without a valid address yet.
    var base: URL?
    var textModel: String
    /// nil: no voices with this service (the Mac's speak).
    var voiceModel: String?
    var voiceBase: URL?
    /// The voice a custom speech model speaks with (others pick per language).
    var customVoice: String?
    /// A custom service's speech recognition model (`/audio/transcriptions`) and its address; nil
    /// when recognition stays on this Mac.
    var hearModel: String? = nil
    var hearBase: URL? = nil
    /// A custom service's notes (实时纪要, 说话人, files' corrections): another model, and with
    /// 另一个服务 another server with its own key. nil: the same as translation.
    var notesModel: String? = nil
    var notesBase: URL? = nil
    /// 另一个服务 is picked: notes use their own key file when there is one.
    var notesOwnService = false
    /// 另一个服务 with an address that can't be used (http to the internet): notes fail the check.
    var notesBadAddress = false

    var hasVoices: Bool { voiceModel != nil && voiceBase != nil }
    /// The meeting is recognized by the custom service instead of on this Mac.
    var transcribes: Bool { provider.id == .custom && hearModel != nil && hearBase != nil }

    /// Notes go somewhere translation doesn't: they get their own check, result and start gate.
    var notesApart: Bool { provider.id == .custom && (notesModel != nil || notesBase != nil || notesOwnService) }

    /// What a notes call is sent with: notes' model at notes' address, the rest as translation.
    var forNotes: AIConfig {
        guard notesApart else { return self }
        var c = self
        if let notesModel { c.textModel = notesModel }
        if let notesBase { c.base = notesBase }
        return c
    }

    /// The voices the room can pick from with this service.
    var voices: [CloudVoice] {
        guard hasVoices else { return [] }
        if provider.id == .custom { return customVoice.map { [CloudVoice(id: $0, gender: "")] } ?? [] }
        return provider.voices
    }

    /// The request body, shaped for the service: each one turns thinking off its own way, and
    /// OpenAI's current models take neither `max_tokens` nor a temperature. A custom service gets
    /// `chat_template_kwargs` (vLLM, SGLang and llama.cpp pass it to the chat template, which is
    /// how Qwen3 turns thinking off); `templateKwargs` false leaves it out for a server that
    /// refused it.
    func shape(_ body: inout [String: Any], maxTokens: Int, templateKwargs: Bool = true) {
        switch provider.id {
        case .ling:
            body["max_tokens"] = maxTokens
            body["temperature"] = 0.2
            body["thinking"] = ["type": "disabled"]
        case .openrouter, .zenmux:
            body["max_tokens"] = maxTokens
            body["temperature"] = 0.2
            body["reasoning"] = ["enabled": false]
        case .openai:
            body["max_completion_tokens"] = maxTokens
            body["reasoning_effort"] = "none"
        case .gemini:
            // No reasoning_effort: Gemini's endpoint refuses "none" (400).
            body["max_tokens"] = maxTokens
            body["temperature"] = 0.2
        case .anthropic:
            // `LingClient.anthropicBody` turns this into a Messages request (thinking set per model there).
            body["max_tokens"] = maxTokens
        case .custom:
            body["max_tokens"] = maxTokens
            body["temperature"] = 0.2
            if templateKwargs { body["chat_template_kwargs"] = ["enable_thinking": false] }
        }
    }

    /// The model thought before answering, which makes every translation slow: a `reasoning_content`
    /// (or `reasoning`) field, reasoning tokens in the usage, or a `<think>` block in the answer.
    static func thought(_ root: [String: Any]) -> Bool {
        let message = ((root["choices"] as? [[String: Any]])?.first?["message"]) as? [String: Any]
        for k in ["reasoning_content", "reasoning"] {
            if let r = message?[k] as? String, !r.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return true }
        }
        let details = (root["usage"] as? [String: Any])?["completion_tokens_details"] as? [String: Any]
        if let n = details?["reasoning_tokens"] as? Int, n > 0 { return true }
        return (message?["content"] as? String)?.contains("<think>") ?? false
    }

    /// Text models from a `/models` reply, recommended ones first. Leaves out what cannot chat
    /// (speech, transcription, images, embeddings) when the service says so, or by name for OpenAI.
    /// Gemini's list names models "models/gemini-…"; its chat takes the bare name.
    static func bareModel(_ id: String) -> String { id.hasPrefix("models/") ? String(id.dropFirst(7)) : id }

    /// A model to start a custom service with when none is set: a fast general one ("flash"), not
    /// one for images, speech or embeddings; else the first listed.
    static func firstChoice(_ catalog: [String]) -> String? {
        let general = catalog.filter { id in
            !["image", "tts", "live", "audio", "embed", "vision", "learnlm", "aqa"].contains { id.lowercased().contains($0) }
        }
        // Aliases that follow the maker's renames first (on Gemini's free tier the Lite one answered quickly).
        if let alias = general.first(where: { $0.hasSuffix("flash-lite-latest") }) ?? general.first(where: { $0.hasSuffix("flash-latest") }) {
            return alias
        }
        return general.first { $0.lowercased().contains("flash") && !$0.lowercased().contains("lite") }
            ?? general.first { $0.lowercased().contains("flash") }
            ?? general.first ?? catalog.first
    }

    static func textModels(fromCatalog data: Data, recommended: [String]) -> [String] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = root["data"] as? [[String: Any]] else { return recommended }
        var ids: [String] = []
        for m in list {
            guard let raw = m["id"] as? String, !raw.hasSuffix(":batch") else { continue }
            let id = AIConfig.bareModel(raw)
            let arch = m["architecture"] as? [String: Any]
            let out = (m["output_modalities"] ?? arch?["output_modalities"]) as? [String]
            if let out, out != ["text"], !out.contains("text") { continue }
            if out == nil, id.range(of: #"(embed|whisper|tts|asr|transcribe|dall-e|image|moderation|realtime|audio|sora|search)"#,
                                    options: .regularExpression) != nil { continue }
            ids.append(id)
        }
        let rest = ids.filter { !recommended.contains($0) }.sorted()
        return recommended + rest
    }
}
