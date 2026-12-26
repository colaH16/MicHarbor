import Foundation
import AudioToolbox
import CoreAudio
import AVFoundation

struct InputDeviceError: LocalizedError {
    let message: String
    var status: OSStatus = noErr

    var errorDescription: String? {
        status == noErr ? message : "\(message) (OSStatus \(status))"
    }
}

private func check(_ status: OSStatus, _ message: String) throws {
    guard status == noErr else { throw InputDeviceError(message: message, status: status) }
}

private func address(
    _ selector: AudioObjectPropertySelector,
    _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
}

private func readValue<T>(
    _ object: AudioObjectID,
    _ property: AudioObjectPropertyAddress,
    _ initial: T,
    _ message: String
) throws -> T {
    var property = property
    var value = initial
    var size = UInt32(MemoryLayout<T>.size)
    let status = withUnsafeMutablePointer(to: &value) {
        AudioObjectGetPropertyData(object, &property, 0, nil, &size, $0)
    }
    try check(status, message)
    return value
}

private func readString(
    _ object: AudioObjectID,
    _ selector: AudioObjectPropertySelector,
    _ message: String
) throws -> String {
    let initial: Unmanaged<CFString>? = nil
    guard let value = try readValue(object, address(selector), initial, message) else {
        throw InputDeviceError(message: message)
    }
    return value.takeRetainedValue() as String
}

struct InputDevice: Identifiable, Equatable {
    fileprivate static let excludedUID = "app.cola16.MicHarbor.input"

    let id: String
    let name: String
    let objectID: AudioDeviceID

    static func available() throws -> [InputDevice] {
        try audioDeviceIDs().compactMap { objectID in
            guard isLiveInput(objectID),
                  let uid = try? readString(objectID, kAudioDevicePropertyDeviceUID, "Unable to read device UID"),
                  uid != excludedUID
            else { return nil }
            let name = (try? readString(objectID, kAudioObjectPropertyName, "Unable to read device name")) ?? uid
            return InputDevice(id: uid, name: name, objectID: objectID)
        }
    }

    private static func isLiveInput(_ objectID: AudioDeviceID) -> Bool {
        let alive = try? readValue(objectID, address(kAudioDevicePropertyDeviceIsAlive), UInt32(0),
                                   "Unable to read device state")
        guard let alive, alive != 0 else { return false }
        var streams = address(kAudioDevicePropertyStreams, kAudioObjectPropertyScopeInput)
        var size: UInt32 = 0
        return AudioObjectGetPropertyDataSize(objectID, &streams, 0, nil, &size) == noErr && size > 0
    }

    /// Object IDs can be reused, so confirm this one still refers to the same device.
    fileprivate func validate() throws {
        guard id != Self.excludedUID else {
            throw InputDeviceError(message: "This device cannot be used as an input")
        }
        let uid = try readString(objectID, kAudioDevicePropertyDeviceUID, "Input device is unavailable")
        guard uid == id, Self.isLiveInput(objectID) else {
            throw InputDeviceError(message: "Input device is unavailable")
        }
    }
}

/// Everything the realtime callback touches; immutable while the unit is running.
private final class RenderState {
    let unit: AudioUnit
    let sampleRate: Double
    let maxFrames: UInt32
    let receive: (UnsafePointer<Float>, Int, Double) -> Void
    let samples: UnsafeMutablePointer<Float>
    let buffers: UnsafeMutablePointer<AudioBufferList>

    init(unit: AudioUnit, sampleRate: Double, maxFrames: UInt32,
         receive: @escaping (UnsafePointer<Float>, Int, Double) -> Void) {
        self.unit = unit
        self.sampleRate = sampleRate
        self.maxFrames = maxFrames
        self.receive = receive
        samples = .allocate(capacity: Int(maxFrames))
        samples.initialize(repeating: 0, count: Int(maxFrames))
        buffers = .allocate(capacity: 1)
        buffers.initialize(to: AudioBufferList(
            mNumberBuffers: 1,
            mBuffers: AudioBuffer(mNumberChannels: 1, mDataByteSize: 0, mData: nil)))
    }

    deinit {
        buffers.deinitialize(count: 1)
        buffers.deallocate()
        samples.deinitialize(count: Int(maxFrames))
        samples.deallocate()
    }
}

private let inputCallback: AURenderCallback = { context, flags, timestamp, bus, frames, _ in
    let state = Unmanaged<RenderState>.fromOpaque(context).takeUnretainedValue()
    guard frames > 0, frames <= state.maxFrames else { return noErr }

    let bytesPerFrame = UInt32(MemoryLayout<Float>.size)
    state.buffers.pointee.mNumberBuffers = 1
    state.buffers.pointee.mBuffers.mNumberChannels = 1
    state.buffers.pointee.mBuffers.mDataByteSize = frames * bytesPerFrame
    state.buffers.pointee.mBuffers.mData = UnsafeMutableRawPointer(state.samples)

    guard AudioUnitRender(state.unit, flags, timestamp, bus, frames, state.buffers) == noErr else {
        return noErr
    }
    let count = min(frames, state.buffers.pointee.mBuffers.mDataByteSize / bytesPerFrame)
    if count > 0 {
        state.receive(UnsafePointer(state.samples), Int(count), state.sampleRate)
    }
    return noErr
}

/// `receive` runs on the realtime audio thread: it must not block, allocate, or call `start`/`stop`.
/// The sample pointer is valid only for the duration of the call.
final class InputTap {
    private let device: InputDevice
    private let receive: (UnsafePointer<Float>, Int, Double) -> Void
    private let queue = DispatchQueue(label: "InputTap.control")
    private var state: RenderState?
    private var wantsRunning = false
    private var rateListener: AudioObjectPropertyListenerBlock?

    init(device: InputDevice, receive: @escaping (UnsafePointer<Float>, Int, Double) -> Void) throws {
        try device.validate()
        self.device = device
        self.receive = receive

        let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.sampleRateChanged()
        }
        var property = address(kAudioDevicePropertyNominalSampleRate)
        try check(AudioObjectAddPropertyListenerBlock(device.objectID, &property, queue, listener),
                  "Unable to observe input sample rate")
        rateListener = listener
    }

    deinit {
        if let rateListener {
            var property = address(kAudioDevicePropertyNominalSampleRate)
            AudioObjectRemovePropertyListenerBlock(device.objectID, &property, queue, rateListener)
        }
        // No other references remain, so the queue is not needed here.
        closeUnit()
    }

    func start() throws {
        try queue.sync {
            guard state == nil else { return }
            try openUnit()
            wantsRunning = true
        }
    }

    func stop() {
        queue.sync {
            wantsRunning = false
            closeUnit()
        }
    }

    /// Runs on `queue`. AUHAL does not resample input, so rebuild at the new hardware rate.
    private func sampleRateChanged() {
        guard wantsRunning else { return }
        if let state,
           let rate = try? readValue(device.objectID, address(kAudioDevicePropertyNominalSampleRate),
                                     Float64(0), "Unable to read sample rate"),
           rate == state.sampleRate {
            return
        }
        closeUnit()
        try? openUnit()
    }

    private func closeUnit() {
        guard let current = state else { return }
        AudioOutputUnitStop(current.unit)
        AudioUnitUninitialize(current.unit)
        AudioComponentInstanceDispose(current.unit)
        // Release the callback context only after the unit is gone.
        state = nil
    }

    private func openUnit() throws {
        try device.validate()

        var description = AudioComponentDescription(
            componentType: kAudioUnitType_Output,
            componentSubType: kAudioUnitSubType_HALOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0)
        guard let component = AudioComponentFindNext(nil, &description) else {
            throw InputDeviceError(message: "Audio input unit not found")
        }
        var instance: AudioUnit?
        try check(AudioComponentInstanceNew(component, &instance), "Unable to create audio input unit")
        guard let unit = instance else {
            throw InputDeviceError(message: "Unable to create audio input unit")
        }

        do {
            let newState = try configure(unit)
            try check(AudioUnitInitialize(unit), "Unable to initialize audio input")
            try check(AudioOutputUnitStart(unit), "Unable to start audio input")
            state = newState
        } catch {
            AudioOutputUnitStop(unit)
            AudioUnitUninitialize(unit)
            AudioComponentInstanceDispose(unit)
            throw error
        }
    }

    private func configure(_ unit: AudioUnit) throws -> RenderState {
        let inputBus: AudioUnitElement = 1
        let outputBus: AudioUnitElement = 0

        func set<T>(_ property: AudioUnitPropertyID, _ scope: AudioUnitScope, _ bus: AudioUnitElement,
                    _ value: T, _ message: String) throws {
            var value = value
            let status = withUnsafePointer(to: &value) {
                AudioUnitSetProperty(unit, property, scope, bus, $0, UInt32(MemoryLayout<T>.size))
            }
            try check(status, message)
        }

        // I/O must be enabled before the device is assigned.
        try set(kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, inputBus, UInt32(1),
                "Unable to enable audio input")
        try set(kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, outputBus, UInt32(0),
                "Unable to disable audio output")
        try set(kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, device.objectID,
                "Unable to select input device")

        var selected = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        try check(AudioUnitGetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                       &selected, &size), "Unable to confirm input device")
        guard selected == device.objectID else {
            throw InputDeviceError(message: "Unexpected input device selected")
        }

        var hardware = AudioStreamBasicDescription()
        size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        try check(AudioUnitGetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, inputBus,
                                       &hardware, &size), "Unable to read input format")
        guard hardware.mSampleRate > 0, hardware.mChannelsPerFrame > 0 else {
            throw InputDeviceError(message: "Input device has no usable format")
        }

        let bytes = UInt32(MemoryLayout<Float>.size)
        let client = AudioStreamBasicDescription(
            mSampleRate: hardware.mSampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagsNativeFloatPacked | kAudioFormatFlagIsNonInterleaved,
            mBytesPerPacket: bytes,
            mFramesPerPacket: 1,
            mBytesPerFrame: bytes,
            mChannelsPerFrame: 1,
            mBitsPerChannel: bytes * 8,
            mReserved: 0)
        try set(kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, inputBus, client,
                "Unable to set capture format")
        try set(kAudioOutputUnitProperty_ChannelMap, kAudioUnitScope_Output, inputBus, Int32(0),
                "Unable to select input channel")

        let range = try? readValue(device.objectID, address(kAudioDevicePropertyBufferFrameSizeRange),
                                   AudioValueRange(), "Unable to read buffer size range")
        let maxFrames = UInt32(min(max(range?.mMaximum ?? 0, 4096), 65536))
        try set(kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, maxFrames,
                "Unable to set maximum buffer size")

        let newState = RenderState(unit: unit, sampleRate: hardware.mSampleRate,
                                   maxFrames: maxFrames, receive: receive)
        let callback = AURenderCallbackStruct(
            inputProc: inputCallback,
            inputProcRefCon: Unmanaged.passUnretained(newState).toOpaque())
        try set(kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, 0, callback,
                "Unable to install input callback")
        return newState
    }
}

private func audioDeviceIDs() throws -> [AudioDeviceID] {
    let system = AudioObjectID(kAudioObjectSystemObject)
    var property = address(kAudioHardwarePropertyDevices)
    var size: UInt32 = 0
    try check(AudioObjectGetPropertyDataSize(system, &property, 0, nil, &size),
              "Unable to list audio devices")
    guard size > 0 else { return [] }

    let stride = MemoryLayout<AudioDeviceID>.stride
    var ids = [AudioDeviceID](repeating: kAudioObjectUnknown, count: Int(size) / stride)
    try check(AudioObjectGetPropertyData(system, &property, 0, nil, &size, &ids),
              "Unable to list audio devices")
    return Array(ids.prefix(Int(size) / stride))
}

struct PreviewDevice: Identifiable, Equatable {
    let id: String
    let name: String
    let objectID: AudioDeviceID
    let rate: Double
    /// Active output data source (e.g. speakers or headphones), if the device has one.
    let source: UInt32?

    static func available() throws -> [PreviewDevice] {
        try audioDeviceIDs().compactMap { try? read($0) }
    }

    /// Reads the current state of a device, throwing unless it is a live physical output.
    private static func read(_ objectID: AudioDeviceID) throws -> PreviewDevice {
        let unavailable = "Output device is unavailable"
        let alive = try readValue(objectID, address(kAudioDevicePropertyDeviceIsAlive), UInt32(0), unavailable)
        let transport = try readValue(objectID, address(kAudioDevicePropertyTransportType), UInt32(0), unavailable)
        let excluded: [UInt32] = [
            kAudioDeviceTransportTypeUnknown,
            kAudioDeviceTransportTypeAggregate,
            kAudioDeviceTransportTypeAutoAggregate,
            kAudioDeviceTransportTypeVirtual
        ]
        var streams = address(kAudioDevicePropertyStreams, kAudioObjectPropertyScopeOutput)
        var size: UInt32 = 0
        try check(AudioObjectGetPropertyDataSize(objectID, &streams, 0, nil, &size), unavailable)
        let uid = try readString(objectID, kAudioDevicePropertyDeviceUID, unavailable)
        let rate = try readValue(objectID, address(kAudioDevicePropertyNominalSampleRate), Float64(0), unavailable)
        guard alive != 0, !excluded.contains(transport), size > 0, (8000...384000).contains(rate),
              uid != InputDevice.excludedUID
        else { throw InputDeviceError(message: unavailable) }

        var sourceProperty = address(kAudioDevicePropertyDataSource, kAudioObjectPropertyScopeOutput)
        var source: UInt32?
        if AudioObjectHasProperty(objectID, &sourceProperty) {
            source = try readValue(objectID, sourceProperty, UInt32(0), "Unable to read output data source")
        }
        let name = (try? readString(objectID, kAudioObjectPropertyName, "Unable to read device name")) ?? uid
        return PreviewDevice(id: uid, name: name, objectID: objectID, rate: rate, source: source)
    }

    /// Confirms the device, its sample rate, and its data source are all unchanged.
    fileprivate func validate() throws {
        let current = try Self.read(objectID)
        guard current.id == id, current.rate == rate, current.source == source else {
            throw InputDeviceError(message: "Output route has changed")
        }
    }
}

/// The realtime callback reads only the immutable fields; `closed` belongs to the control queue.
private final class PreviewState {
    let unit: AudioUnit
    let feed: PreviewFeed
    let rate: Double
    var closed = false

    init(unit: AudioUnit, feed: PreviewFeed, rate: Double) {
        self.unit = unit
        self.feed = feed
        self.rate = rate
    }
}

private let previewCallback: AURenderCallback = { context, flags, _, _, frames, data in
    guard let data else { return noErr }
    let state = Unmanaged<PreviewState>.fromOpaque(context).takeUnretainedValue()
    let buffers = UnsafeMutableAudioBufferListPointer(data)
    let bytes = Int(frames) * MemoryLayout<Float>.size

    guard frames > 0, buffers.count > 0, let mono = buffers[0].mData,
          Int(buffers[0].mDataByteSize) >= bytes
    else {
        for buffer in buffers {
            if let samples = buffer.mData { memset(samples, 0, Int(buffer.mDataByteSize)) }
        }
        flags.pointee.insert(.unitRenderAction_OutputIsSilence)
        return noErr
    }

    mhMonitorRead(state.feed.queue, mono.assumingMemoryBound(to: Float.self), Int32(frames), state.rate)
    for index in 1..<buffers.count {
        if let copy = buffers[index].mData {
            memcpy(copy, mono, min(bytes, Int(buffers[index].mDataByteSize)))
        }
    }
    return noErr
}

/// Plays the monitor queue on one pinned output device. If the route changes, playback stops
/// permanently and a new player must be created.
final class PreviewPlayer {
    private let device: PreviewDevice
    private let state: PreviewState
    private let control = DispatchQueue(label: "PreviewPlayer.control")
    private let listener: AudioObjectPropertyListenerBlock
    private var observed: [AudioObjectPropertyAddress] = []

    init(device: PreviewDevice, feed: PreviewFeed) throws {
        try device.validate()

        var description = AudioComponentDescription(
            componentType: kAudioUnitType_Output,
            componentSubType: kAudioUnitSubType_HALOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0)
        guard let component = AudioComponentFindNext(nil, &description) else {
            throw InputDeviceError(message: "Audio output unit not found")
        }
        var instance: AudioUnit?
        try check(AudioComponentInstanceNew(component, &instance), "Unable to create audio output unit")
        guard let unit = instance else {
            throw InputDeviceError(message: "Unable to create audio output unit")
        }

        let state = PreviewState(unit: unit, feed: feed, rate: device.rate)
        self.device = device
        self.state = state
        listener = { [weak state] _, _ in
            guard let state, !state.closed else { return }
            // Do not wait for a fresh device query: a quick replug may already
            // have restored the previous values by the time the query completes.
            state.feed.stop()
            state.closed = true
            AudioOutputUnitStop(state.unit)
        }

        // All stored properties are set, so deinit cleans up if anything below throws.
        try configure()
        try check(AudioUnitInitialize(unit), "Unable to initialize audio output")
        try observeRoute()
        try control.sync {
            // Listeners are active, so a change after this check will stop the unit.
            try device.validate()
            guard !state.closed, feed.active else {
                throw InputDeviceError(message: "Output route has changed")
            }
            try check(AudioOutputUnitStart(unit), "Unable to start audio output")
        }
    }

    deinit {
        for var property in observed {
            AudioObjectRemovePropertyListenerBlock(device.objectID, &property, control, listener)
        }
        // The listener never retains the player, so deinit cannot run on `control`.
        control.sync {
            state.closed = true
            AudioOutputUnitStop(state.unit)
            AudioUnitUninitialize(state.unit)
            AudioComponentInstanceDispose(state.unit)
        }
    }

    private func observeRoute() throws {
        var properties = [
            address(kAudioDevicePropertyDeviceIsAlive),
            address(kAudioDevicePropertyNominalSampleRate),
            address(kAudioDevicePropertyStreams, kAudioObjectPropertyScopeOutput)
        ]
        if device.source != nil {
            properties.append(address(kAudioDevicePropertyDataSource, kAudioObjectPropertyScopeOutput))
        }
        for var property in properties {
            try check(AudioObjectAddPropertyListenerBlock(device.objectID, &property, control, listener),
                      "Unable to observe output route")
            observed.append(property)
        }
    }

    private func set<T>(_ property: AudioUnitPropertyID, _ scope: AudioUnitScope, _ bus: AudioUnitElement,
                        _ value: T, _ message: String) throws {
        var value = value
        let status = withUnsafePointer(to: &value) {
            AudioUnitSetProperty(state.unit, property, scope, bus, $0, UInt32(MemoryLayout<T>.size))
        }
        try check(status, message)
    }

    private func configure() throws {
        let unit = state.unit
        try set(kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, UInt32(1),
                "Unable to enable audio output")
        try set(kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, UInt32(0),
                "Unable to disable audio input")
        try set(kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, device.objectID,
                "Unable to select output device")

        var selected = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        try check(AudioUnitGetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                       &selected, &size), "Unable to confirm output device")
        guard selected == device.objectID else {
            throw InputDeviceError(message: "Unexpected output device selected")
        }

        var hardware = AudioStreamBasicDescription()
        size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        try check(AudioUnitGetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 0,
                                       &hardware, &size), "Unable to read output format")
        guard hardware.mSampleRate == device.rate, hardware.mChannelsPerFrame > 0 else {
            throw InputDeviceError(message: "Output device has no usable format")
        }

        let bytes = UInt32(MemoryLayout<Float>.size)
        let client = AudioStreamBasicDescription(
            mSampleRate: device.rate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagsNativeFloatPacked | kAudioFormatFlagIsNonInterleaved,
            mBytesPerPacket: bytes,
            mFramesPerPacket: 1,
            mBytesPerFrame: bytes,
            mChannelsPerFrame: min(hardware.mChannelsPerFrame, 2),
            mBitsPerChannel: bytes * 8,
            mReserved: 0)
        try set(kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, client,
                "Unable to set playback format")

        let range = try? readValue(device.objectID, address(kAudioDevicePropertyBufferFrameSizeRange),
                                   AudioValueRange(), "Unable to read buffer size range")
        let maxFrames = UInt32(min(max(range?.mMaximum ?? 0, 4096), 65536))
        try set(kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, maxFrames,
                "Unable to set maximum buffer size")

        let callback = AURenderCallbackStruct(
            inputProc: previewCallback,
            inputProcRefCon: Unmanaged.passUnretained(state).toOpaque())
        try set(kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, callback,
                "Unable to install output callback")
    }
}
