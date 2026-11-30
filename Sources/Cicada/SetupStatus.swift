import AVFoundation
import SwiftUI

/// What a call needs and whether this Mac has it, for the panel's 准备情况 card: hearing the other
/// side (system audio, 读出译文 with a voice), and, once 同声传译 is on, being heard (virtual mic,
/// microphone, the talk key, your language's speech model). An AI service is optional. Pure.
struct SetupCheck: Equatable {
    enum Item: String, CaseIterable { case systemAudio, readAloud, voice, virtualMic, mic, talkKey, speechModel, aiKey }

    var systemAudio = false
    var readAloud = false
    var voice = false
    var speaking = false
    var virtualMic = false
    var mic = false
    var talkKey = false
    var speechModel = false
    var aiKey = false

    /// The items that apply now, in the order they are set up.
    var items: [Item] {
        var out: [Item] = [.systemAudio, .readAloud]
        if readAloud { out.append(.voice) }
        if speaking { out += [.virtualMic, .mic, .talkKey, .speechModel] }
        out.append(.aiKey)
        return out
    }

    func done(_ item: Item) -> Bool {
        switch item {
        case .systemAudio: systemAudio
        case .readAloud: readAloud
        case .voice: voice
        case .virtualMic: virtualMic
        case .mic: mic
        case .talkKey: talkKey
        case .speechModel: speechModel
        case .aiKey: aiKey
        }
    }

    /// Better translation, not needed for a call.
    static func optional(_ item: Item) -> Bool { item == .aiKey }

    var missing: [Item] { items.filter { !done($0) && !Self.optional($0) } }
    /// Share of what a call needs that is done, 0...1 (the optional AI service doesn't count).
    var progress: Double {
        let needed = items.filter { !Self.optional($0) }
        return needed.isEmpty ? 1 : Double(needed.count - missing.count) / Double(needed.count)
    }
    var ready: Bool { missing.isEmpty }
}

extension AppModel {
    var setupCheck: SetupCheck {
        let target = listen.resolvedTarget
        return SetupCheck(
            systemAudio: systemAudioOK,
            readAloud: settings.readAloud,
            voice: canReadAloud(target) || liveActive,
            speaking: settings.speakEnabled,
            virtualMic: virtualMic != nil,
            mic: micStatus == .authorized,
            talkKey: !talkNeedsPermission,
            speechModel: installed.isEmpty || installed.contains(settings.speakFrom),
            aiKey: ling.hasKey)
    }

    /// Downloads the speech model for the language you speak (同声传译 hears you with it).
    func installSpeakModel() {
        let locale = settings.speakFrom
        Task {
            do {
                try await Recognition.install(locale)
                await listen.refreshInstalledLocales()
                refresh()
            } catch {
                debugLog("speak model \(locale) install failed: \(error)")
            }
        }
    }
}

/// The panel's 准备情况: one green line once a call is ready, else what is left with a button each.
struct SetupStatusCard: View {
    @ObservedObject var model: AppModel
    @ObservedObject var settings: AppSettings
    @State private var expanded = false

    var body: some View {
        let check = model.setupCheck
        VStack(alignment: .leading, spacing: 8) {
            Button { withAnimation(.easeOut(duration: 0.15)) { expanded.toggle() } } label: {
                HStack(spacing: 8) {
                    Image(systemName: check.ready ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                        .foregroundStyle(check.ready ? Palette.ok : Palette.accent)
                    Text(check.ready ? L("准备好了，可以开会") : L("还差 \(check.missing.count) 步"))
                        .font(.system(size: 13, weight: .semibold)).foregroundStyle(Palette.ink)
                    Spacer()
                    Image(systemName: "chevron.down").font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Palette.tertiary)
                        .rotationEffect(.degrees(expanded || !check.ready ? 180 : 0))
                    SetupRing(progress: check.progress)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            // Not ready: the list stays open, it is what to do next.
            if expanded || !check.ready {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(check.items, id: \.self) { row($0, done: check.done($0)) }
                }
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
        .background(RoundedRectangle(cornerRadius: 11).fill(check.ready ? Palette.ground : Palette.accentPale))
    }

    private func row(_ item: SetupCheck.Item, done: Bool) -> some View {
        let optional = SetupCheck.optional(item)
        return HStack(spacing: 8) {
            Image(systemName: done ? "checkmark" : optional ? "circle.dashed" : "circle")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(done ? Palette.ok : optional ? Palette.tertiary : Palette.accent)
                .frame(width: 14)
            Text(title(item)).font(.system(size: 12))
                .foregroundStyle(done ? Palette.secondary : Palette.ink).lineLimit(1)
            if optional && !done {
                Text("可选").font(.system(size: 10)).foregroundStyle(Palette.tertiary)
            }
            Spacer(minLength: 4)
            if !done, let action = action(item) {
                Button(action.title, action: action.run)
                    .buttonStyle(.plain).font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Palette.accentInk).fixedSize()
            }
        }
    }

    private func title(_ item: SetupCheck.Item) -> String {
        switch item {
        case .systemAudio: L("听电脑里的声音")
        case .readAloud: L("读出译文")
        case .voice: L("\(targetName(model.listen.resolvedTarget))的声音")
        case .virtualMic: L("虚拟麦克风")
        case .mic: L("麦克风权限")
        case .talkKey: L("按住说话的按键权限")
        case .speechModel: L("\(settings.speakFromLang.name)语音模型")
        case .aiKey: L("AI 服务（翻译更准）")
        }
    }

    private func action(_ item: SetupCheck.Item) -> (title: String, run: () -> Void)? {
        switch item {
        case .systemAudio: (L("允许"), model.requestSystemAudio)
        case .readAloud: (L("打开"), { settings.readAloud = true })
        case .voice: (L("设置"), { model.openSettings(.language) })
        case .virtualMic: (L("安装"), { model.openSettings(.speak) })
        case .mic: (L("允许"), model.requestMicrophone)
        case .talkKey: (L("去允许"), model.allowTalkKey)
        case .speechModel: (L("下载"), model.installSpeakModel)
        case .aiKey: (L("填 key"), { model.openSettings(.ai) })
        }
    }
}

/// How much of the setup is done, as a ring with the percentage in it: accent while steps are
/// left, green once a call is ready.
struct SetupRing: View {
    let progress: Double
    var size: CGFloat = 34

    var body: some View {
        let done = progress >= 1
        ZStack {
            Circle().stroke(Palette.line, lineWidth: 3.5)
            Circle().trim(from: 0, to: max(0.001, progress))
                .stroke(done ? Palette.ok : Palette.accent, style: StrokeStyle(lineWidth: 3.5, lineCap: .round))
                .rotationEffect(.degrees(-90))
            Text(verbatim: "\(Int((progress * 100).rounded()))%")
                .font(.system(size: size * 0.25, weight: .bold).monospacedDigit())
                .foregroundStyle(done ? Palette.ok : Palette.ink)
        }
        .frame(width: size, height: size)
        .animation(.easeOut(duration: 0.3), value: progress)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(L("设置完成 \(Int((progress * 100).rounded()))%"))
    }
}
