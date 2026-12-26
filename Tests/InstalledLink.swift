import CoreAudio
import Foundation

// Read-only integration check. Requires the signed driver, not a microphone grant.
@main struct InstalledLink {
    static func main() throws {
        let link = try Link.discover()
        try link.verify()
        print("PASS installed device, plug-in membership and signature")
        for id in [AudioObjectID(0), AudioObjectID(kAudioObjectSystemObject), AudioObjectID.max] {
            do {
                try Link(device: id, epoch: link.epoch).verify()
                fatalError("Wrong device accepted")
            } catch is LinkError {
                continue
            }
        }
        print("PASS rejected unknown, system and invalid device IDs")
    }
}
