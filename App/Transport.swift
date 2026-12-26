import Foundation
import CoreAudio
import Security

struct LinkError: LocalizedError {
    var message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

struct Link: Equatable {
    let device: AudioDeviceID
    let epoch: UInt32
    var running: Bool { epoch & 1 == 1 }

    private static let version: UInt32 = 0x4d480001
    private static func address(_ selector: UInt32) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: 0)
    }

    static func discover() throws -> Link {
        var property = address(kAudioHardwarePropertyTranslateUIDToDevice)
        var uid = "app.cola16.MicHarbor.input" as CFString
        var id = AudioDeviceID(0)
        var size = UInt32(MemoryLayout.size(ofValue: id))
        let status = withUnsafePointer(to: &uid) {
            AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &property,
                UInt32(MemoryLayout<CFString>.size), $0, &size, &id)
        }
        guard status == 0, id != 0 else { throw LinkError("가상 마이크 설치 필요") }
        var raw: Unmanaged<CFData>?
        var info = address(0x6d687374) // mhst
        size = UInt32(MemoryLayout.size(ofValue: raw))
        guard AudioObjectGetPropertyData(id, &info, 0, nil, &size, &raw) == noErr,
              let bytes = raw?.takeRetainedValue() else { throw LinkError("드라이버 응답 없음") }
        let data = bytes as Data
        guard data.count == 8, data.withUnsafeBytes({ $0.loadUnaligned(as: UInt32.self) }) == version
        else { throw LinkError("드라이버 버전 불일치") }
        return Link(device: id, epoch: data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 4, as: UInt32.self) })
    }

    func verify() throws {
        let path = "/Library/Audio/Plug-Ins/HAL/MicHarbor.driver"
        var plugIn = AudioObjectID(0)
        var expected = "app.cola16.MicHarbor.driver" as CFString
        var property = Self.address(kAudioHardwarePropertyTranslateBundleIDToPlugIn)
        var size: UInt32 = 4
        let status = withUnsafePointer(to: &expected) {
            AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &property,
                UInt32(MemoryLayout<CFString>.size), $0, &size, &plugIn)
        }
        guard status == 0, size == 4, plugIn != 0,
              plugIn != AudioObjectID(kAudioObjectSystemObject) else {
            throw LinkError("드라이버 소유자 확인 실패")
        }
        property = Self.address(kAudioObjectPropertyClass)
        var kind = AudioClassID(0)
        size = 4
        guard AudioObjectGetPropertyData(plugIn, &property, 0, nil, &size, &kind) == 0,
              size == 4, kind == kAudioPlugInClassID else {
            throw LinkError("드라이버 소유자 확인 실패")
        }
        property = Self.address(kAudioPlugInPropertyBundleID)
        var bundle: Unmanaged<CFString>?
        size = UInt32(MemoryLayout.size(ofValue: bundle))
        guard AudioObjectGetPropertyData(plugIn, &property, 0, nil, &size, &bundle) == 0,
              let actual = bundle?.takeRetainedValue(),
              actual as String == "app.cola16.MicHarbor.driver" else {
            throw LinkError("가상 장치 식별 실패")
        }
        property = Self.address(kAudioPlugInPropertyDeviceList)
        size = 0
        guard AudioObjectGetPropertyDataSize(plugIn, &property, 0, nil, &size) == 0, size == 4 else {
            throw LinkError("가상 장치 식별 실패")
        }
        var listed = AudioDeviceID(0)
        guard AudioObjectGetPropertyData(plugIn, &property, 0, nil, &size, &listed) == 0,
              size == 4, listed == device else {
            throw LinkError("가상 장치 식별 실패")
        }
        var code: SecStaticCode?
        var rule: SecRequirement?
        guard let team = Bundle.main.object(forInfoDictionaryKey: "MHTeam") as? String,
              team.range(of: "^[A-Z0-9]{10}$", options: .regularExpression) != nil,
              SecStaticCodeCreateWithPath(URL(fileURLWithPath: path) as CFURL, [], &code) == errSecSuccess,
              let code else { throw LinkError("서명된 앱과 드라이버가 필요해요") }
        let req = "anchor apple generic and identifier \"app.cola16.MicHarbor.driver\" and certificate leaf[subject.OU] = \"\(team)\""
        guard SecRequirementCreateWithString(req as CFString, [], &rule) == errSecSuccess, let rule,
              SecStaticCodeCheckValidity(code, [], rule) == errSecSuccess
        else { throw LinkError("드라이버 서명 확인 실패") }
    }

    func send(key: UUID, samples: [Float]? = nil) throws {
        var packet = Data(capacity: 1952)
        func add<T>(_ value: T) { withUnsafeBytes(of: value) { packet.append(contentsOf: $0) } }
        add(Self.version)
        add(epoch)
        add(key.uuid)
        add(mach_continuous_time())
        if let samples { samples.withUnsafeBytes { packet.append(contentsOf: $0) } }
        var data = packet as CFData
        var info = Self.address(0x6d68696e) // mhin
        let status = withUnsafePointer(to: &data) {
            AudioObjectSetPropertyData(device, &info, 0, nil, UInt32(MemoryLayout<CFData>.size), $0)
        }
        guard status == 0 else { throw LinkError("가상 마이크 전송 실패 (\(status))") }
    }
}
