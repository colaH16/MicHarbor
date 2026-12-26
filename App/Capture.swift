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

        // A device may vanish during enumeration, so individual failures are skipped.
        return ids.prefix(Int(size) / stride).compactMap { objectID in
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
