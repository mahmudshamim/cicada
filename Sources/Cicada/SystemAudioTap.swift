import AppKit
import AVFoundation
import AudioToolbox
import CoreAudio
import CoreMedia
import Speech

// MARK: - System audio tap

/// Captures the audio that is currently going to the default output device.
/// This uses Core Audio process taps, so it only needs the "System Audio
/// Recording" privacy grant and never asks for Screen Recording.
/// Whether 系统音频录制 was allowed. Refused, the tap still starts and hears only silence, so
/// starting proves nothing; TCC's own preflight is the one way to tell (loaded at run time; nil
/// when it isn't there, and then starting is taken as allowed, as before).
enum SystemAudioPermission {
    enum Status { case granted, denied, unknown }

    static func status() -> Status? {
        typealias Preflight = @convention(c) (CFString, CFDictionary?) -> Int32
        guard let tcc = dlopen("/System/Library/PrivateFrameworks/TCC.framework/Versions/A/TCC", RTLD_LAZY),
              let sym = dlsym(tcc, "TCCAccessPreflight") else { return nil }
        switch unsafeBitCast(sym, to: Preflight.self)("kTCCServiceAudioCapture" as CFString, nil) {
        case 0: return .granted
        case 1: return .denied
        default: return .unknown
        }
    }
}

/// What the guide knows of 系统音频录制. Refused, turning it on later in System Settings only takes
/// once Cicada is reopened (macOS says so too), so the guide offers that.
enum SystemAudioAccess: Equatable {
    case unknown, granted, refused

    /// `tapRan`: listening to the system audio (not the room), which only runs once allowed; pausing
    /// doesn't take that away. `status`: what TCC says, nil when it can't be read.
    func next(status: SystemAudioPermission.Status?, tapRan: Bool) -> Self {
        let now: Self = tapRan ? .granted : self
        switch status {
        case nil: return now
        case .granted: return .granted
        case .denied: return .refused
        // Not yet asked as far as TCC can tell: a tap that ran says otherwise.
        case .unknown: return now == .granted ? .granted : .unknown
        }
    }
}

/// How loud the Mac's own sound is played back while the tap replays it (`SystemAudioTap.replay`).
/// The main thread sets `target`; the audio thread glides to it, so a dip under 读出译文 never clicks.
final class ReplayLevel: @unchecked Sendable {
    /// target, current gain, and the loudest sample in and out since `takePeaks` (debug).
    private let pointer = UnsafeMutablePointer<Float>.allocate(capacity: 4)
    init() { pointer[0] = 1; pointer[1] = 1; pointer[2] = 0; pointer[3] = 0 }
    /// Audio thread: the loudest sample captured and played back this buffer.
    func note(input: Float, output: Float) {
        if input > pointer[2] { pointer[2] = input }
        if output > pointer[3] { pointer[3] = output }
    }
    /// Debug (`replayState`): the gain now and the loudest samples since the last call.
    func takePeaks() -> (gain: Float, input: Float, output: Float) {
        defer { pointer[2] = 0; pointer[3] = 0 }
        return (pointer[1], pointer[2], pointer[3])
    }
    deinit { pointer.deallocate() }
    /// 1 is the sound as it was; 0 silent.
    var target: Float {
        get { pointer[0] }
        set { pointer[0] = max(0, min(1, newValue)) }
    }
    /// Audio thread only: `count` samples of gain, from where the last buffer ended toward `target`
    /// at full scale per `seconds`.
    func ramp(into gains: UnsafeMutablePointer<Float>, count: Int, rate: Double, seconds: Double = 0.25) {
        let step = Float(1 / max(1, rate * seconds))
        var now = pointer[1]
        let goal = pointer[0]
        for i in 0..<count {
            if now < goal { now = min(goal, now + step) } else if now > goal { now = max(goal, now - step) }
            gains[i] = now
        }
        pointer[1] = now
    }
}

final class SystemAudioTap {
    /// 读出译文 with the original lowered: the tap mutes what the Mac plays while it is read, and this
    /// unit plays it back on the same device at `replay.target`. Muted only *while tapped*: when the
    /// tap stops (or Cicada quits or crashes) the Mac's sound goes straight out again. nil: a plain tap.
    var replay: ReplayLevel?
    /// Called on the real-time audio thread. Must not block.
    var onAudio: ((AVAudioPCMBuffer) -> Void)?
    /// Called on the main queue when the output device changes its sample rate. A Bluetooth headset
    /// drops to 16 or 24 kHz when a meeting opens its mic: the tap's format no longer matches and it
    /// hears nothing, so it must start again.
    var onRateChange: (() -> Void)?
    private var rateListener: (device: AudioObjectID, block: AudioObjectPropertyListenerBlock)?
    private static let rateAddress = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyNominalSampleRate,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )

    private var audioUnit: AudioUnit?
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var clientFormat: AVAudioFormat?
    private var monoFormat: AVAudioFormat?
    private var renderBuffer: AVAudioPCMBuffer?
    /// Frames of `renderBuffer` the last input render filled, for the replay.
    private var renderedFrames: UInt32 = 0
    private var replayRate: Double = 48_000
    private var gains: UnsafeMutablePointer<Float>?

    static func defaultOutputDevice() -> AudioObjectID? {
        var device = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &device)
        if status != noErr || device == kAudioObjectUnknown { return nil }
        return device
    }

    private static func sampleRate(_ device: AudioObjectID) -> Float64? {
        var rate: Float64 = 0
        var size = UInt32(MemoryLayout<Float64>.size)
        var addr = rateAddress
        let status = AudioObjectGetPropertyData(device, &addr, 0, nil, &size, &rate)
        return status == noErr && rate > 0 ? rate : nil
    }

    static func ownProcessObject() -> AudioObjectID? {
        var pid = getpid()
        var obj = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr,
                                                UInt32(MemoryLayout<pid_t>.size), &pid, &size, &obj)
        return status == noErr && obj != kAudioObjectUnknown ? obj : nil
    }

    /// How many input channels a device has: a headset, AirPods or a virtual machine's sound
    /// device has a microphone on the same device as its speakers.
    static func inputChannels(_ device: AudioObjectID) -> Int {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioObjectPropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device, &addr, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(device, &addr, 0, nil, &size, raw) == noErr else { return 0 }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    private static func defaultOutputUID() -> String? {
        guard let device = defaultOutputDevice() else { return nil }
        var uid: CFString = "" as CFString
        var size = UInt32(MemoryLayout<CFString>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = withUnsafeMutablePointer(to: &uid) { ptr in
            AudioObjectGetPropertyData(device, &addr, 0, nil, &size, ptr)
        }
        if status != noErr { return nil }
        return uid as String
    }

    private func fail(_ code: Int, _ message: String) -> NSError {
        stop()
        return NSError(domain: "LiveSubsAudio", code: code, userInfo: [NSLocalizedDescriptionKey: message])
    }

    func start() throws {
        stop()

        // Exclude our own process so the app's spoken translations never
        // come back in as subtitles.
        let desc = CATapDescription(stereoGlobalTapButExcludeProcesses: Self.ownProcessObject().map { [$0] } ?? [])
        desc.name = "Cicada"
        desc.isPrivate = true
        if replay != nil { desc.muteBehavior = .mutedWhenTapped }

        var tap = AudioObjectID(kAudioObjectUnknown)
        var status = AudioHardwareCreateProcessTap(desc, &tap)
        guard status == noErr else { throw fail(Int(status), L("无法创建系统音频 Tap（\(status)）")) }
        tapID = tap

        guard let outputUID = Self.defaultOutputUID() else { throw fail(-1, L("找不到默认输出设备")) }

        let aggregateUID = "com.wquguru.cicada.\(UUID().uuidString)"
        let aggregate: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Cicada Tap",
            kAudioAggregateDeviceUIDKey: aggregateUID,
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outputUID]],
            kAudioAggregateDeviceTapListKey: [[
                kAudioSubTapUIDKey: desc.uuid.uuidString,
                kAudioSubTapDriftCompensationKey: true,
            ]],
        ]
        var aggregateID = AudioObjectID(kAudioObjectUnknown)
        status = AudioHardwareCreateAggregateDevice(aggregate as CFDictionary, &aggregateID)
        guard status == noErr else { throw fail(Int(status), L("无法创建音频聚合设备（\(status)）")) }
        self.aggregateID = aggregateID

        var component = AudioComponentDescription(
            componentType: kAudioUnitType_Output,
            componentSubType: kAudioUnitSubType_HALOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0
        )
        guard let found = AudioComponentFindNext(nil, &component) else { throw fail(-2, L("找不到 HAL 音频组件")) }
        var unit: AudioUnit?
        status = AudioComponentInstanceNew(found, &unit)
        guard status == noErr, let unit else { throw fail(Int(status), L("无法创建音频单元（\(status)）")) }
        audioUnit = unit

        // The output side only plays the replay; otherwise it stays off.
        var enableOutput: UInt32 = replay != nil ? 1 : 0
        AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0,
                             &enableOutput, UInt32(MemoryLayout<UInt32>.size))
        var enableInput: UInt32 = 1
        AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1,
                             &enableInput, UInt32(MemoryLayout<UInt32>.size))

        var device = aggregateID
        status = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                      &device, UInt32(MemoryLayout<AudioObjectID>.size))
        guard status == noErr else { throw fail(Int(status), L("无法连接音频聚合设备（\(status)）")) }

        // Two rates. The unit can't convert on its input side, so the client format takes the rate
        // the unit reports, or every render fails with -10863. But the samples come at the
        // aggregate's rate, which the output device sets: a headset in a call runs it at 16 kHz while
        // the unit still says 48, and read as 48 kHz those samples are a third of the speed and
        // nothing is recognized. AudioRouter resamples from the aggregate's rate.
        var hardware = AudioStreamBasicDescription()
        var hardwareSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        let read = AudioUnitGetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 1,
                                        &hardware, &hardwareSize)
        let sampleRate = read == noErr && hardware.mSampleRate > 0 ? hardware.mSampleRate : 48_000
        let samplesRate = Self.sampleRate(aggregateID) ?? sampleRate
        debugLog("audio tap: unit at \(Int(sampleRate)) Hz, samples at \(Int(samplesRate)) Hz")
        var asbd = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved,
            mBytesPerPacket: 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 32,
            mReserved: 0
        )
        guard let clientFormat = AVAudioFormat(streamDescription: &asbd) else { throw fail(-3, L("无法创建音频格式")) }
        self.clientFormat = clientFormat
        self.monoFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: samplesRate, channels: 1, interleaved: false)
        // Pre-allocate so the real-time callback normally doesn't allocate.
        self.renderBuffer = AVAudioPCMBuffer(pcmFormat: clientFormat, frameCapacity: 4096)

        status = AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1,
                                      &asbd, UInt32(MemoryLayout<AudioStreamBasicDescription>.size))
        guard status == noErr else { throw fail(Int(status), L("无法设置音频格式（\(status)）")) }

        // The aggregate's inputs are the output device's own inputs first, then the tap. When the
        // output device has a microphone (a headset, AirPods, a virtual machine's sound device),
        // the first two channels are that microphone, not what the Mac plays: skip past them.
        let mics = Self.defaultOutputDevice().map(Self.inputChannels) ?? 0
        if mics > 0 {
            var map: [Int32] = [Int32(mics), Int32(mics + 1)]
            status = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_ChannelMap, kAudioUnitScope_Output, 1,
                                          &map, UInt32(MemoryLayout<Int32>.size * map.count))
            debugLog("audio tap: output device has \(mics) input channels, reading the tap from channel \(mics) (\(status))")
        }

        if replay != nil {
            // The replay goes out at the device's own rate: input and output run on one clock, a
            // buffer in for a buffer out, so nothing drifts and the delay is one I/O cycle.
            var out = asbd
            out.mSampleRate = samplesRate
            replayRate = samplesRate
            gains = UnsafeMutablePointer<Float>.allocate(capacity: 8192)
            status = AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0,
                                          &out, UInt32(MemoryLayout<AudioStreamBasicDescription>.size))
            var play = AURenderCallbackStruct(
                inputProc: { refCon, _, _, _, frames, data in
                    let tap = Unmanaged<SystemAudioTap>.fromOpaque(refCon).takeUnretainedValue()
                    return tap.play(frames: frames, into: data)
                },
                inputProcRefCon: Unmanaged.passUnretained(self).toOpaque()
            )
            if status == noErr {
                status = AudioUnitSetProperty(unit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0,
                                              &play, UInt32(MemoryLayout<AURenderCallbackStruct>.size))
            }
            // Without a replay the Mac would stay muted: refuse, and the caller starts a plain tap.
            guard status == noErr else { throw fail(Int(status), "replay setup failed (\(status))") }
            debugLog("audio tap: replaying the Mac's sound at \(Int(samplesRate)) Hz (original under 读出译文)")
        }

        var callback = AURenderCallbackStruct(
            inputProc: { refCon, _, timestamp, bus, frames, _ in
                let tap = Unmanaged<SystemAudioTap>.fromOpaque(refCon).takeUnretainedValue()
                return tap.render(timestamp: timestamp, bus: bus, frames: frames)
            },
            inputProcRefCon: Unmanaged.passUnretained(self).toOpaque()
        )
        status = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, 0,
                                      &callback, UInt32(MemoryLayout<AURenderCallbackStruct>.size))
        guard status == noErr else { throw fail(Int(status), L("无法设置音频回调（\(status)）")) }

        status = AudioUnitInitialize(unit)
        guard status == noErr else { throw fail(Int(status), L("无法初始化音频单元（\(status)）")) }
        status = AudioOutputUnitStart(unit)
        guard status == noErr else { throw fail(Int(status), L("无法启动音频采集（\(status)）")) }

        if let output = Self.defaultOutputDevice() {
            let was = Self.sampleRate(output) ?? 0
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                guard let self, let now = Self.sampleRate(output), now != was else { return }
                debugLog("audio tap: output rate \(Int(was)) → \(Int(now)) Hz, starting again")
                self.onRateChange?()
            }
            var addr = Self.rateAddress
            if AudioObjectAddPropertyListenerBlock(output, &addr, .main, block) == noErr {
                rateListener = (output, block)
            }
        }
    }

    private func render(timestamp: UnsafePointer<AudioTimeStamp>, bus: UInt32, frames: UInt32) -> OSStatus {
        guard let unit = audioUnit, let clientFormat else { return noErr }
        var pcm = renderBuffer
        if pcm == nil || pcm!.frameCapacity < frames {
            pcm = AVAudioPCMBuffer(pcmFormat: clientFormat, frameCapacity: frames)
            renderBuffer = pcm
        }
        guard let pcm else { return noErr }
        pcm.frameLength = frames
        var flags = AudioUnitRenderActionFlags()
        let status = AudioUnitRender(unit, &flags, timestamp, bus, frames, pcm.mutableAudioBufferList)
        guard status == noErr else { renderedFrames = 0; return status }
        renderedFrames = frames

        guard let monoFormat, let mono = AVAudioPCMBuffer(pcmFormat: monoFormat, frameCapacity: frames),
              let src = pcm.floatChannelData, let dst = mono.floatChannelData else {
            return noErr
        }
        mono.frameLength = frames
        let n = Int(frames)
        if pcm.format.channelCount >= 2 {
            for i in 0..<n {
                dst[0][i] = (src[0][i] + src[1][i]) * 0.5
            }
        } else {
            memcpy(dst[0], src[0], n * MemoryLayout<Float>.size)
        }
        onAudio?(mono)
        return noErr
    }

    /// The output side of the replay: what the input side just captured, at `replay`'s level.
    private func play(frames: UInt32, into data: UnsafeMutablePointer<AudioBufferList>?) -> OSStatus {
        guard let data else { return noErr }
        let out = UnsafeMutableAudioBufferListPointer(data)
        let n = Int(frames)
        guard let replay, let gains, n <= 8192, let pcm = renderBuffer, let src = pcm.floatChannelData else {
            for b in out { if let p = b.mData { memset(p, 0, Int(b.mDataByteSize)) } }
            return noErr
        }
        let have = min(n, Int(renderedFrames))
        replay.ramp(into: gains, count: n, rate: replayRate)
        let channels = Int(pcm.format.channelCount)
        var peakIn: Float = 0, peakOut: Float = 0
        for (c, b) in out.enumerated() {
            guard let p = b.mData?.assumingMemoryBound(to: Float.self) else { continue }
            let s = src[min(c, channels - 1)]
            for i in 0..<have {
                p[i] = s[i] * gains[i]
                peakIn = max(peakIn, abs(s[i])); peakOut = max(peakOut, abs(p[i]))
            }
            for i in have..<n { p[i] = 0 }
        }
        replay.note(input: peakIn, output: peakOut)
        return noErr
    }

    func stop() {
        if let (device, block) = rateListener {
            var addr = Self.rateAddress
            AudioObjectRemovePropertyListenerBlock(device, &addr, .main, block)
        }
        rateListener = nil
        if let unit = audioUnit {
            AudioOutputUnitStop(unit)
            AudioUnitUninitialize(unit)
            AudioComponentInstanceDispose(unit)
        }
        audioUnit = nil
        if aggregateID != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(aggregateID)
        }
        aggregateID = kAudioObjectUnknown
        if tapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tapID)
        }
        tapID = kAudioObjectUnknown
        clientFormat = nil
        monoFormat = nil
        renderBuffer = nil
        renderedFrames = 0
        gains?.deallocate()
        gains = nil
    }

    deinit { stop() }
}

