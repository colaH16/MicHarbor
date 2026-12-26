import AudioToolbox
import CoreAudio
import Foundation

private let sampleRate: Float64 = 48_000
private let maxFrames = 1_024

private func fourCC(_ s: String) -> UInt32 { s.utf8.reduce(0) { $0 << 8 | UInt32($1) } }

enum EffectError: LocalizedError {
    case missingComponent(String)
    case duplicateID(UUID)
    case invalidFrameCount(Int)
    case invalidState(String)
    case unsupportedFormat(String, OSStatus)
    case audioUnit(String, String, OSStatus)

    var errorDescription: String? {
        switch self {
        case .missingComponent(let name): return "\(name) is not installed."
        case .duplicateID(let id): return "Duplicate effect ID \(id)."
        case .invalidFrameCount(let n): return "Invalid frame count \(n); expected 0...\(maxFrames)."
        case .invalidState(let name): return "The saved state is invalid or does not belong to \(name)."
        case .unsupportedFormat(let name, let s): return "\(name) supports neither mono nor stereo at 48 kHz (\(s))."
        case .audioUnit(let name, let operation, let s): return "\(name): \(operation) failed (\(s))."
        }
    }
}

struct Effect: Identifiable, Codable, Equatable {
    var id = UUID()
    let subtype: UInt32
    let manufacturer: UInt32
    let name: String
    var enabled = true
    var state: Data? = nil

    /// Lists every registered 'aufx' component without instantiating any of them.
    static func catalog() -> [Effect] {
        var query = AudioComponentDescription()
        query.componentType = kAudioUnitType_Effect
        var result: [Effect] = []
        var seen = Set<UInt64>()
        var current: AudioComponent?
        while let component = AudioComponentFindNext(current, &query) {
            current = component
            var d = AudioComponentDescription()
            guard AudioComponentGetDescription(component, &d) == noErr,
                  seen.insert(UInt64(d.componentSubType) << 32 | UInt64(d.componentManufacturer)).inserted
            else { continue }
            var cfName: Unmanaged<CFString>?
            let status = AudioComponentCopyName(component, &cfName)
            let copied = cfName?.takeRetainedValue() as String?
            let name = status == noErr ? copied ?? "Unnamed Audio Unit" : "Unnamed Audio Unit"
            result.append(Effect(subtype: d.componentSubType, manufacturer: d.componentManufacturer, name: name))
        }
        return result.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// Fresh instances (new IDs) on every access.
    static var defaults: [Effect] {
        [("vois", "Apple: AUSoundIsolation"),
         ("mcmp", "Apple: AUMultibandCompressor"),
         ("lmtr", "Apple: AUPeakLimiter")].map {
            Effect(subtype: fourCC($0.0), manufacturer: kAudioUnitManufacturer_Apple, name: $0.1)
        }
    }
}

// MARK: - Input callback

private struct RenderContext {
    var input: UnsafeMutablePointer<Float> // Two consecutive planes of maxFrames samples.
    var channels = 0
    var frames = 0
    var start: Float64 = 0
    var status: OSStatus = noErr
}

private func pullInput(_ refCon: UnsafeMutableRawPointer,
                       _ flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
                       _ time: UnsafePointer<AudioTimeStamp>,
                       _ bus: UInt32,
                       _ count: UInt32,
                       _ data: UnsafeMutablePointer<AudioBufferList>?) -> OSStatus {
    let context = refCon.assumingMemoryBound(to: RenderContext.self)
    func fail(_ status: OSStatus) -> OSStatus {
        context.pointee.status = status
        return status
    }
    let c = context.pointee
    let n = Int(count)
    guard bus == 0, let data else { return fail(kAudio_ParamError) }
    guard n <= c.frames else { return fail(kAudioUnitErr_TooManyFramesToProcess) }

    // An AU may split its pull into smaller slices, located by sample time.
    var offset = 0
    if n != c.frames, time.pointee.mFlags.contains(.sampleTimeValid) {
        let delta = time.pointee.mSampleTime - c.start
        guard delta >= 0, delta + Float64(n) <= Float64(c.frames) else { return fail(kAudio_ParamError) }
        offset = Int(delta)
    }

    let buffers = UnsafeMutableAudioBufferListPointer(data)
    guard buffers.count == c.channels else { return fail(kAudioUnitErr_FormatNotSupported) }
    let bytes = n * MemoryLayout<Float>.stride
    for i in 0..<buffers.count {
        let source = c.input + i * maxFrames + offset
        if let destination = buffers[i].mData {
            guard Int(buffers[i].mDataByteSize) >= bytes else { return fail(kAudio_ParamError) }
            memmove(destination, source, bytes)
        } else {
            buffers[i].mData = UnsafeMutableRawPointer(source)
        }
        buffers[i].mNumberChannels = 1
        buffers[i].mDataByteSize = UInt32(bytes)
    }
    return noErr
}

// MARK: - Hosted Audio Unit

private final class Node {
    let unit: AudioUnit
    private let effect: Effect
    private let samples: UnsafeMutablePointer<Float> // Planes: input L, input R, output L, output R.
    private let context: UnsafeMutablePointer<RenderContext>
    private var outputs: UnsafeMutableAudioBufferListPointer
    private var outputChannels = 1

    init(_ effect: Effect) throws {
        self.effect = effect
        unit = try Node.instantiate(effect)
        samples = .allocate(capacity: 4 * maxFrames)
        samples.initialize(repeating: 0, count: 4 * maxFrames)
        context = .allocate(capacity: 1)
        context.initialize(to: RenderContext(input: samples))
        outputs = AudioBufferList.allocate(maximumBuffers: 2)
        // Every stored property is set, so deinit cleans up if anything below throws.
        if let state = effect.state { try restore(state) }
        try configure()
    }

    deinit {
        // The unit goes first: it holds pointers to the context and buffers.
        AudioUnitUninitialize(unit)
        AudioComponentInstanceDispose(unit)
        free(outputs.unsafeMutablePointer)
        context.deinitialize(count: 1)
        context.deallocate()
        samples.deinitialize(count: 4 * maxFrames)
        samples.deallocate()
    }

    private static func instantiate(_ effect: Effect) throws -> AudioUnit {
        var query = AudioComponentDescription()
        query.componentType = kAudioUnitType_Effect
        query.componentSubType = effect.subtype
        query.componentManufacturer = effect.manufacturer
        var found = AudioComponentDescription()
        // Comparing the result rejects zero codes, which the search treats as wildcards.
        guard let component = AudioComponentFindNext(nil, &query),
              AudioComponentGetDescription(component, &found) == noErr,
              found.componentSubType == effect.subtype,
              found.componentManufacturer == effect.manufacturer
        else { throw EffectError.missingComponent(effect.name) }

        var instance: AudioUnit?
        var status: OSStatus
        let external = found.componentManufacturer != kAudioUnitManufacturer_Apple
        if external || AudioComponentFlags(rawValue: found.componentFlags).contains(.requiresAsyncInstantiation) {
            final class Result: @unchecked Sendable {
                var instance: AudioUnit?
                var status: OSStatus = noErr
                deinit { if let instance { AudioComponentInstanceDispose(instance) } }
            }
            let result = Result()
            let done = DispatchSemaphore(value: 0)
            AudioComponentInstantiate(component, external ? [.loadOutOfProcess] : []) {
                result.instance = $0
                result.status = $1
                done.signal()
            }
            // Hosts construct nodes off the main thread. Dispose any late result.
            guard done.wait(timeout: .now() + 5) == .success else {
                throw EffectError.audioUnit(effect.name, "timeout", kAudioUnitErr_FailedInitialization)
            }
            instance = result.instance
            result.instance = nil
            status = result.status
        } else {
            status = AudioComponentInstanceNew(component, &instance)
        }
        guard status == noErr, let instance else {
            if let instance { AudioComponentInstanceDispose(instance) }
            if status == noErr { status = kAudioUnitErr_FailedInitialization }
            throw EffectError.audioUnit(effect.name, "instantiation", status)
        }
        return instance
    }

    private func check(_ status: OSStatus, _ operation: String) throws {
        guard status == noErr else { throw EffectError.audioUnit(effect.name, operation, status) }
    }

    private func set<T>(_ property: AudioUnitPropertyID, _ scope: AudioUnitScope, _ value: T) -> OSStatus {
        withUnsafePointer(to: value) {
            AudioUnitSetProperty(unit, property, scope, 0, $0, UInt32(MemoryLayout<T>.size))
        }
    }

    // MARK: Format negotiation

    private func configure() throws {
        // Optional property: many units do not implement it.
        _ = set(kAudioUnitProperty_OfflineRender, kAudioUnitScope_Global, UInt32(0))
        try check(set(kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, UInt32(maxFrames)),
                  "setting maximum frames")
        let callback = AURenderCallbackStruct(inputProc: pullInput,
                                              inputProcRefCon: UnsafeMutableRawPointer(context))
        let layouts = channelLayouts()
        var last: OSStatus = kAudioUnitErr_FormatNotSupported
        // Prefer true mono, then dual mono through stereo, then asymmetric layouts.
        for (input, output) in [(1, 1), (2, 2), (1, 2), (2, 1)] where Node.supports(layouts, input, output) {
            last = set(kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, Node.format(input))
            guard last == noErr else { continue }
            last = set(kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, Node.format(output))
            guard last == noErr else { continue }
            last = set(kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, callback)
            guard last == noErr else { continue }
            last = AudioUnitInitialize(unit)
            if last == noErr {
                if accepted(kAudioUnitScope_Input, input), accepted(kAudioUnitScope_Output, output) {
                    context.pointee.channels = input
                    outputChannels = output
                    return
                }
                last = kAudioUnitErr_FormatNotSupported
            }
            AudioUnitUninitialize(unit)
        }
        throw EffectError.unsupportedFormat(effect.name, last)
    }

    private static func format(_ channels: Int) -> AudioStreamBasicDescription {
        AudioStreamBasicDescription(
            mSampleRate: sampleRate, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagsNativeFloatPacked | kAudioFormatFlagIsNonInterleaved,
            mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4,
            mChannelsPerFrame: UInt32(channels), mBitsPerChannel: 32, mReserved: 0)
    }

    private func accepted(_ scope: AudioUnitScope, _ channels: Int) -> Bool {
        var f = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        let required = kAudioFormatFlagIsFloat | kAudioFormatFlagIsNonInterleaved
        return AudioUnitGetProperty(unit, kAudioUnitProperty_StreamFormat, scope, 0, &f, &size) == noErr
            && f.mSampleRate == sampleRate && f.mFormatID == kAudioFormatLinearPCM
            && f.mFormatFlags & required == required && f.mBitsPerChannel == 32
            && f.mChannelsPerFrame == UInt32(channels)
    }

    private func channelLayouts() -> [AUChannelInfo] {
        let property = kAudioUnitProperty_SupportedNumChannels
        let stride = MemoryLayout<AUChannelInfo>.stride
        var size: UInt32 = 0
        guard AudioUnitGetPropertyInfo(unit, property, kAudioUnitScope_Global, 0, &size, nil) == noErr,
              Int(size) >= stride else { return [] }
        var layouts = [AUChannelInfo](repeating: AUChannelInfo(inChannels: 0, outChannels: 0),
                                      count: Int(size) / stride)
        size = UInt32(layouts.count * stride)
        guard AudioUnitGetProperty(unit, property, kAudioUnitScope_Global, 0, &layouts, &size) == noErr
        else { return [] }
        return Array(layouts.prefix(Int(size) / stride))
    }

    private static func supports(_ layouts: [AUChannelInfo], _ input: Int, _ output: Int) -> Bool {
        // An effect that publishes no layouts accepts any matching channel count.
        if layouts.isEmpty { return input == output }
        func matches(_ declared: Int, _ count: Int) -> Bool {
            declared == count || declared == -1 || (declared <= -2 && count <= -declared)
        }
        return layouts.contains {
            let i = Int($0.inChannels), o = Int($0.outChannels)
            if i == -1 && o == -1 { return input == output }
            if (i == -1 && o == -2) || (i == -2 && o == -1) { return true }
            return matches(i, input) && matches(o, output)
        }
    }

    // MARK: State

    private func belongs(_ plist: Any) -> Bool {
        guard let dictionary = plist as? [String: Any] else { return false }
        func matches(_ key: String, _ code: UInt32) -> Bool {
            // Codes may be stored as signed 32-bit integers.
            (dictionary[key] as? NSNumber).map { UInt32(truncatingIfNeeded: $0.int64Value) == code } ?? false
        }
        return matches(kAUPresetTypeKey, kAudioUnitType_Effect)
            && matches(kAUPresetSubtypeKey, effect.subtype)
            && matches(kAUPresetManufacturerKey, effect.manufacturer)
    }

    private func restore(_ data: Data) throws {
        guard let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
              belongs(plist) else { throw EffectError.invalidState(effect.name) }
        let object = plist as AnyObject
        let status = withExtendedLifetime(object) {
            set(kAudioUnitProperty_ClassInfo, kAudioUnitScope_Global, Unmanaged<AnyObject>.passUnretained(object))
        }
        try check(status, "restoring state")
    }

    func resetHistory() throws {
        try check(AudioUnitReset(unit, kAudioUnitScope_Global, 0), "clearing audio history")
    }

    func state() throws -> Data {
        var reference: Unmanaged<AnyObject>?
        var size = UInt32(MemoryLayout<Unmanaged<AnyObject>?>.size)
        let status = withUnsafeMutablePointer(to: &reference) {
            AudioUnitGetProperty(unit, kAudioUnitProperty_ClassInfo, kAudioUnitScope_Global, 0, $0, &size)
        }
        try check(status, "reading state")
        guard let plist = reference?.takeRetainedValue(), belongs(plist) else {
            throw EffectError.invalidState(effect.name)
        }
        return try PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0)
    }

    // MARK: Rendering

    /// Processes the mono signal in place; the signal is untouched if this throws.
    func render(_ signal: UnsafeMutablePointer<Float>, frames: Int, time: Float64) throws {
        let bytes = frames * MemoryLayout<Float>.stride
        // Separate planes, because the unit may process its input buffers in place.
        for i in 0..<context.pointee.channels { memcpy(samples + i * maxFrames, signal, bytes) }
        context.pointee.frames = frames
        context.pointee.start = time
        context.pointee.status = noErr

        outputs.count = outputChannels
        for i in 0..<outputChannels {
            outputs[i] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(bytes),
                                     mData: UnsafeMutableRawPointer(samples + (2 + i) * maxFrames))
        }
        var flags = AudioUnitRenderActionFlags()
        var stamp = AudioTimeStamp()
        stamp.mSampleTime = time
        stamp.mFlags = .sampleTimeValid
        let status = AudioUnitRender(unit, &flags, &stamp, 0, UInt32(frames), outputs.unsafeMutablePointer)
        // Some units swallow input errors, so the callback's own status is checked too.
        try check(context.pointee.status, "input callback")
        try check(status, "render")

        guard outputs.count == outputChannels,
              outputs.allSatisfy({ $0.mNumberChannels == 1 && $0.mDataByteSize >= UInt32(bytes) })
        else { throw EffectError.audioUnit(effect.name, "short output", kAudio_ParamError) }
        if flags.contains(.unitRenderAction_OutputIsSilence) {
            memset(signal, 0, bytes)
            return
        }
        guard let left = outputs[0].mData?.assumingMemoryBound(to: Float.self) else {
            throw EffectError.audioUnit(effect.name, "render output", kAudio_ParamError)
        }
        if outputChannels == 1 {
            memcpy(signal, left, bytes)
        } else {
            guard let right = outputs[1].mData?.assumingMemoryBound(to: Float.self) else {
                throw EffectError.audioUnit(effect.name, "render output", kAudio_ParamError)
            }
            for i in 0..<frames { signal[i] = 0.5 * (left[i] + right[i]) }
        }
    }
}

// MARK: - Chain

/// Not thread-safe: the host serializes every call, including release, on a non-realtime queue.
/// To change order or enabled flags, build a new chain from an edited `snapshot()`.
final class EffectChain {
    private let entries: [(effect: Effect, node: Node?)]
    private let active: [Node]
    private let signal: UnsafeMutablePointer<Float>
    private var sampleTime: Float64 = 0

    /// Throws if any enabled effect cannot be loaded, restored or configured.
    /// Disabled effects are loaded for editing; if that fails, their saved state is kept verbatim.
    init(_ effects: [Effect]) throws {
        var entries: [(effect: Effect, node: Node?)] = []
        var seen = Set<UUID>()
        for effect in effects {
            guard seen.insert(effect.id).inserted else { throw EffectError.duplicateID(effect.id) }
            let node: Node?
            if effect.enabled { node = try Node(effect) } else { node = try? Node(effect) }
            entries.append((effect: effect, node: node))
        }
        self.entries = entries
        active = entries.compactMap { $0.effect.enabled ? $0.node : nil }
        signal = .allocate(capacity: maxFrames)
        signal.initialize(repeating: 0, count: maxFrames)
    }

    deinit {
        signal.deinitialize(count: maxFrames)
        signal.deallocate()
    }

    func preflight() throws {
        let silence = [Float](repeating: 0, count: 480)
        var rendered = silence
        try render(silence, &rendered, frames: 480)
        guard rendered.allSatisfy(\.isFinite) else {
            throw EffectError.audioUnit("AU", "invalid output", kAudio_ParamError)
        }
    }

    /// Input and output may alias. On error, output is left unwritten.
    func render(_ input: UnsafePointer<Float>, _ output: UnsafeMutablePointer<Float>, frames: Int) throws {
        guard (0...maxFrames).contains(frames) else { throw EffectError.invalidFrameCount(frames) }
        guard frames > 0 else { return }
        // Advance even on failure: units may return cached audio for a repeated timestamp.
        defer { sampleTime += Float64(frames) }
        let bytes = frames * MemoryLayout<Float>.stride
        memcpy(signal, input, bytes)
        for node in active { try node.render(signal, frames: frames, time: sampleTime) }
        memcpy(output, signal, bytes)
    }

    // A live editor can outlast the capture session. Clear delay lines before
    // attaching its graph to a different input, receiver or capture session.
    func resetHistory() throws {
        for node in active { try node.resetHistory() }
        sampleTime = 0
        signal.update(repeating: 0, count: maxFrames)
    }

    // Compare just the open AU. ClassInfo also covers changes made in native views
    // that don't send parameter-change notifications to the host.
    func editorState(_ id: UUID) throws -> Data? {
        try entries.first(where: { $0.effect.id == id })?.node?.state()
    }

    /// Current effects in order, with original IDs and live parameter state, including disabled ones.
    func snapshot() throws -> [Effect] {
        try entries.map { entry in
            var effect = entry.effect
            if let node = entry.node { effect.state = try node.state() }
            return effect
        }
    }

    /// The returned unit is valid only while this chain is alive.
    func unit(for id: UUID) -> AudioUnit? {
        entries.first { $0.effect.id == id }?.node?.unit
    }
}
