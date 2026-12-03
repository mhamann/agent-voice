// mic-users: print the processes currently capturing audio input (one per line:
// pid<TAB>bundle id<TAB>executable path). Used by the agent-voice daemon to detect
// meetings (Zoom, Teams, Meet in a browser, ...) without needing mic permission.
// Build: xcrun swiftc -O mic-users.swift -o mic-users
import CoreAudio
import Foundation

func addr(_ sel: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector: sel, mScope: kAudioObjectPropertyScopeGlobal,
                               mElement: kAudioObjectPropertyElementMain)
}

let system = AudioObjectID(kAudioObjectSystemObject)
var a = addr(kAudioHardwarePropertyProcessObjectList)
var size: UInt32 = 0
guard AudioObjectGetPropertyDataSize(system, &a, 0, nil, &size) == noErr, size > 0 else { exit(0) }
var objs = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
guard AudioObjectGetPropertyData(system, &a, 0, nil, &size, &objs) == noErr else { exit(1) }

for o in objs {
    var ra = addr(kAudioProcessPropertyIsRunningInput)
    var running: UInt32 = 0
    var rs = UInt32(MemoryLayout<UInt32>.size)
    guard AudioObjectGetPropertyData(o, &ra, 0, nil, &rs, &running) == noErr, running != 0 else { continue }
    var pa = addr(kAudioProcessPropertyPID)
    var pid: pid_t = 0
    var ps = UInt32(MemoryLayout<pid_t>.size)
    AudioObjectGetPropertyData(o, &pa, 0, nil, &ps, &pid)
    var ba = addr(kAudioProcessPropertyBundleID)
    var bid: Unmanaged<CFString>?
    var bs = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    var bundle = ""
    if AudioObjectGetPropertyData(o, &ba, 0, nil, &bs, &bid) == noErr, let b = bid {
        bundle = b.takeRetainedValue() as String
    }
    var buf = [CChar](repeating: 0, count: 4096)
    let path = proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 ? String(cString: buf) : ""
    print("\(pid)\t\(bundle)\t\(path)")
}
