// agent-duck: play an alert clip while ducking all other system audio (Core Audio process taps, macOS 14.2+).
//
//   agent-duck --level 0.15 [--volume 1.0] [--chime file] --status statusfile voice.wav
//
// A global process tap (excluding this process) with muteBehavior .mutedWhenTapped silences every
// other app's direct output. Its audio arrives as input on a private aggregate device built on the
// default output device; the IOProc writes  tap * gain + clip  to the output. gain ramps
// 1 -> level before the clip and back to 1 after it, then the tap is destroyed and audio returns
// to normal. Private taps/aggregates die with the process, so a crash can't leave audio muted.
// Writes "played" (or "error: ...") to --status so the caller can fall back to plain playback.

import AVFoundation
import AudioToolbox
import CoreAudio
import Foundation

// ---------------------------------------------------------------- args
var level: Float = 0.15
var volume: Float = 1.0
var chimePath: String?
var statusPath: String?
var voicePath: String?
var it = CommandLine.arguments.dropFirst().makeIterator()
while let a = it.next() {
    switch a {
    case "--level": level = Float(it.next() ?? "") ?? level
    case "--volume": volume = Float(it.next() ?? "") ?? volume
    case "--chime": chimePath = it.next()
    case "--status": statusPath = it.next()
    default: voicePath = a
    }
}

func writeStatus(_ s: String) {
    if let p = statusPath { try? s.write(toFile: p, atomically: true, encoding: .utf8) }
    FileHandle.standardError.write((s + "\n").data(using: .utf8)!)
}

let t0 = Date()
func progress(_ s: String) {
    FileHandle.standardError.write(String(format: "[%.3f] %@\n", Date().timeIntervalSince(t0), s).data(using: .utf8)!)
}

func fail(_ msg: String) -> Never {
    writeStatus("error: " + msg)
    exit(1)
}

guard let voicePath else { fail("usage: agent-duck [--level L] [--volume V] [--chime F] [--status F] voice.wav") }

// ---------------------------------------------------------------- Core Audio helpers
let systemObject = AudioObjectID(kAudioObjectSystemObject)

func addr(_ sel: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector: sel, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
}

func getID(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector) -> AudioObjectID {
    var a = addr(sel)
    var v = AudioObjectID(kAudioObjectUnknown)
    var size = UInt32(MemoryLayout<AudioObjectID>.size)
    AudioObjectGetPropertyData(obj, &a, 0, nil, &size, &v)
    return v
}

func getString(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector) -> String? {
    var a = addr(sel)
    var ref: Unmanaged<CFString>?
    var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    guard AudioObjectGetPropertyData(obj, &a, 0, nil, &size, &ref) == noErr, let ref else { return nil }
    return ref.takeRetainedValue() as String
}

func getRate(_ obj: AudioObjectID) -> Double {
    var a = addr(kAudioDevicePropertyNominalSampleRate)
    var v: Float64 = 0
    var size = UInt32(MemoryLayout<Float64>.size)
    AudioObjectGetPropertyData(obj, &a, 0, nil, &size, &v)
    return v
}

func ownProcessObject() -> AudioObjectID? {
    var a = addr(kAudioHardwarePropertyTranslatePIDToProcessObject)
    var pid = getpid()
    var obj = AudioObjectID(kAudioObjectUnknown)
    var size = UInt32(MemoryLayout<AudioObjectID>.size)
    let st = AudioObjectGetPropertyData(systemObject, &a, UInt32(MemoryLayout<pid_t>.size), &pid, &size, &obj)
    return (st == noErr && obj != kAudioObjectUnknown) ? obj : nil
}

// ---------------------------------------------------------------- load clip (chime + gap + voice) as mono Float32 at `rate`
func loadMono(_ path: String, rate: Double, gain: Float) throws -> [Float] {
    let file = try AVAudioFile(forReading: URL(fileURLWithPath: path))
    let src = file.processingFormat
    guard let inBuf = AVAudioPCMBuffer(pcmFormat: src, frameCapacity: AVAudioFrameCount(file.length)) else { return [] }
    try file.read(into: inBuf)
    let dst = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false)!
    guard let conv = AVAudioConverter(from: src, to: dst) else { throw NSError(domain: "conv", code: 1) }
    conv.downmix = true
    let cap = AVAudioFrameCount(Double(inBuf.frameLength) * rate / src.sampleRate) + 4096
    let outBuf = AVAudioPCMBuffer(pcmFormat: dst, frameCapacity: cap)!
    var done = false
    var err: NSError?
    conv.convert(to: outBuf, error: &err) { _, status in
        if done { status.pointee = .endOfStream; return nil }
        done = true
        status.pointee = .haveData
        return inBuf
    }
    if let err { throw err }
    let p = outBuf.floatChannelData![0]
    return (0..<Int(outBuf.frameLength)).map { p[$0] * gain }
}

// ---------------------------------------------------------------- set up tap + aggregate
_ = getID(systemObject, kAudioHardwarePropertyDefaultOutputDevice) // connect to coreaudiod so we have a process object
let outDev = getID(systemObject, kAudioHardwarePropertyDefaultOutputDevice)
guard outDev != kAudioObjectUnknown, let outUID = getString(outDev, kAudioDevicePropertyDeviceUID) else { fail("no default output device") }

// A process tap only runs while some tapped process is producing audio. If nothing else is
// playing there is nothing to duck: tell the caller to play the clip directly.
func otherProcessesPlaying() -> [pid_t] {
    var a = addr(kAudioHardwarePropertyProcessObjectList)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(systemObject, &a, 0, nil, &size) == noErr, size > 0 else { return [] }
    var objs = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
    guard AudioObjectGetPropertyData(systemObject, &a, 0, nil, &size, &objs) == noErr else { return [] }
    var pids: [pid_t] = []
    for o in objs {
        var ra = addr(kAudioProcessPropertyIsRunningOutput)
        var running: UInt32 = 0
        var rs = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(o, &ra, 0, nil, &rs, &running) == noErr, running != 0 else { continue }
        var pa = addr(kAudioProcessPropertyPID)
        var pid: pid_t = 0
        var ps = UInt32(MemoryLayout<pid_t>.size)
        AudioObjectGetPropertyData(o, &pa, 0, nil, &ps, &pid)
        if pid != getpid() { pids.append(pid) }
    }
    return pids
}

let playing = otherProcessesPlaying()
if playing.isEmpty {
    writeStatus("noaudio")
    exit(0)
}
progress("other audio playing from pids \(playing)")

var rate = getRate(outDev)
if rate <= 0 { rate = 48000 }

// ---------------------------------------------------------------- build the clip
var clip: [Float] = []
do {
    if let chimePath, FileManager.default.fileExists(atPath: chimePath) {
        clip += try loadMono(chimePath, rate: rate, gain: 0.5)
        clip += [Float](repeating: 0, count: Int(rate * 0.12))
    }
    clip += try loadMono(voicePath, rate: rate, gain: volume)
} catch {
    fail("could not load audio: \(error)")
}

progress("clip ready: \(clip.count) frames @ \(rate)")

let exclude = ownProcessObject().map { [$0] } ?? []
let tapDesc = CATapDescription(stereoGlobalTapButExcludeProcesses: exclude)
tapDesc.uuid = UUID()
tapDesc.name = "agent-voice-duck"
tapDesc.isPrivate = true
// Start UNMUTED: tapped audio takes ~160 ms to start flowing, and muting before then would leave
// a hole in the music. We switch to muted once the tap is delivering audio (see below).
tapDesc.muteBehavior = .unmuted

var tapID = AudioObjectID(kAudioObjectUnknown)
var st = AudioHardwareCreateProcessTap(tapDesc, &tapID)
guard st == noErr else { fail("AudioHardwareCreateProcessTap failed: \(st)") }
progress("tap created \(tapID), excluding \(exclude)")

func setMute(_ b: CATapMuteBehavior) -> OSStatus {
    tapDesc.muteBehavior = b
    var a = addr(kAudioTapPropertyDescription)
    var ref = Unmanaged.passUnretained(tapDesc)
    return AudioObjectSetPropertyData(tapID, &a, 0, nil, UInt32(MemoryLayout<Unmanaged<CATapDescription>>.size), &ref)
}

let aggDesc: [String: Any] = [
    kAudioAggregateDeviceNameKey: "agent-voice-duck",
    kAudioAggregateDeviceUIDKey: UUID().uuidString,
    kAudioAggregateDeviceMainSubDeviceKey: outUID,
    kAudioAggregateDeviceIsPrivateKey: true,
    kAudioAggregateDeviceIsStackedKey: false,
    kAudioAggregateDeviceTapAutoStartKey: true,
    kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outUID]],
    kAudioAggregateDeviceTapListKey: [[kAudioSubTapDriftCompensationKey: true, kAudioSubTapUIDKey: tapDesc.uuid.uuidString]],
]
var aggID = AudioObjectID(kAudioObjectUnknown)
st = AudioHardwareCreateAggregateDevice(aggDesc as CFDictionary, &aggID)
guard st == noErr else { AudioHardwareDestroyProcessTap(tapID); fail("AudioHardwareCreateAggregateDevice failed: \(st)") }
progress("aggregate created \(aggID) on \(outUID)")

// Small I/O buffer keeps the latency of the rerouted audio (and any switch artifact) short.
func setBufferFrames(_ dev: AudioObjectID, _ want: UInt32) -> UInt32 {
    var ra = addr(kAudioDevicePropertyBufferFrameSizeRange)
    var range = AudioValueRange()
    var rs = UInt32(MemoryLayout<AudioValueRange>.size)
    var frames = want
    if AudioObjectGetPropertyData(dev, &ra, 0, nil, &rs, &range) == noErr {
        frames = UInt32(max(range.mMinimum, min(range.mMaximum, Double(want))))
    }
    var a = addr(kAudioDevicePropertyBufferFrameSize)
    AudioObjectSetPropertyData(dev, &a, 0, nil, UInt32(MemoryLayout<UInt32>.size), &frames)
    var got: UInt32 = 0
    var gs = UInt32(MemoryLayout<UInt32>.size)
    AudioObjectGetPropertyData(dev, &a, 0, nil, &gs, &got)
    return got
}
let wantFrames = UInt32(ProcessInfo.processInfo.environment["DUCK_BUFFER"].flatMap { UInt32($0) } ?? 64)
let bufFrames = setBufferFrames(aggID, wantFrames)
progress("buffer \(bufFrames) frames (\(String(format: "%.1f", Double(bufFrames) / rate * 1000)) ms)")
func getU32(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope) -> UInt32 {
    var a = AudioObjectPropertyAddress(mSelector: sel, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    var v: UInt32 = 0
    var size = UInt32(MemoryLayout<UInt32>.size)
    AudioObjectGetPropertyData(obj, &a, 0, nil, &size, &v)
    return v
}
let outLatency = Int(getU32(aggID, kAudioDevicePropertyLatency, kAudioObjectPropertyScopeOutput)
    + getU32(aggID, kAudioDevicePropertySafetyOffset, kAudioObjectPropertyScopeOutput)) + Int(bufFrames)
progress("output path latency ≈ \(outLatency) frames (\(String(format: "%.1f", Double(outLatency) / rate * 1000)) ms)")
// Optional overlap: start our copy DUCK_LEAD_MS before muting the apps (DUCK_FADE=1 fades it in).
// Listening tests preferred no lead (0 ms, no fade): an overlap is heard as doubling.
let leadFrames = ProcessInfo.processInfo.environment["DUCK_LEAD_MS"].flatMap { Double($0) }.map { Int($0 * rate / 1000) } ?? 0
let fadeInLead = (ProcessInfo.processInfo.environment["DUCK_FADE"] ?? "0") == "1"

// ---------------------------------------------------------------- timeline + IOProc
// phase 0 (warm-up): apps still play directly; we output silence and wait for tap audio.
// phase 1 (ducking): apps muted; we output tap * gain(t) + clip. t counts from the switch.
// phase 2 (handback): apps unmuted again; our copy of the tap fades out over `handback` frames.
let rampDown = Int(rate * 0.30), pre = Int(rate * 0.35)
let hold = Int(rate * 0.25), rampUp = Int(rate * 0.60)
let clipEnd = pre + clip.count
let total = clipEnd + hold + rampUp
let handback = Int(rate * 0.012)

func gainAt(_ n: Int) -> Float {
    if n < rampDown { return 1 + (level - 1) * Float(n) / Float(rampDown) }
    if n < clipEnd + hold { return level }
    let t = Float(n - clipEnd - hold) / Float(rampUp)
    return level + (1 - level) * min(1, t)
}

final class State: @unchecked Sendable {
    var phase = 0
    var frame = 0        // timeline position (phase 1)
    var endFrame = 0     // frames since handback started (phase 2)
    var tapFlowing = false
    var peak: Float = 0
    var calls = 0
    var finished = false
    var handedBack = false
}
let state = State()
let done = DispatchSemaphore(value: 0)
let handedBack = DispatchSemaphore(value: 0)
let tapChannels = 2

var procID: AudioDeviceIOProcID?
st = AudioDeviceCreateIOProcIDWithBlock(&procID, aggID, nil) { _, inInput, _, outOutput, _ in
    let ins = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inInput))
    let outs = UnsafeMutableAudioBufferListPointer(outOutput)

    // The tap's (stereo) stream is appended after any input streams of the output device.
    var tapBufs: [(ptr: UnsafeMutablePointer<Float>, ch: Int)] = []
    var collected = 0
    for b in ins.reversed() where collected < tapChannels {
        guard let d = b.mData else { continue }
        tapBufs.insert((d.assumingMemoryBound(to: Float.self), Int(b.mNumberChannels)), at: 0)
        collected += Int(b.mNumberChannels)
    }
    func tapSample(_ f: Int, _ c: Int) -> Float {
        guard collected > 0 else { return 0 }
        var c = min(c, collected - 1)
        for tb in tapBufs {
            if c < tb.ch { return tb.ptr[f * tb.ch + c] }
            c -= tb.ch
        }
        return 0
    }

    state.calls += 1
    let phase = state.phase
    var frames = 0
    var outChBase = 0
    for b in outs {
        guard let d = b.mData else { continue }
        let p = d.assumingMemoryBound(to: Float.self)
        let ch = Int(b.mNumberChannels)
        frames = Int(b.mDataByteSize) / (MemoryLayout<Float>.size * max(ch, 1))
        for f in 0..<frames {
            var g: Float = 0
            var v: Float = 0
            switch phase {
            case 1:
                let n = state.frame + f
                g = gainAt(n)
                if fadeInLead && n < leadFrames { g *= Float(n) / Float(leadFrames) }
                let ci = n - pre
                if ci >= 0 && ci < clip.count { v = clip[ci] }
            case 2:
                g = max(0, 1 - Float(state.endFrame + f) / Float(handback))
            default:
                g = 0
            }
            for c in 0..<ch {
                let t = tapSample(f, outChBase + c)
                if outChBase + c == 0 {
                    if t != 0 { state.tapFlowing = true }
                    state.peak = max(state.peak, abs(t))
                }
                p[f * ch + c] = max(-1, min(1, t * g + v))
            }
        }
        outChBase += ch
    }
    switch phase {
    case 1:
        state.frame += frames
        if state.frame >= total && !state.finished { state.finished = true; done.signal() }
    case 2:
        state.endFrame += frames
        if state.endFrame >= handback && !state.handedBack { state.handedBack = true; handedBack.signal() }
    default:
        break
    }
}
guard st == noErr, let procID else { fail("AudioDeviceCreateIOProcIDWithBlock failed: \(st)") }

for sig in [SIGINT, SIGTERM] {
    signal(sig) { _ in exit(1) } // private tap/aggregate are released when the process exits
}

st = AudioDeviceStart(aggID, procID)
guard st == noErr else { fail("AudioDeviceStart failed: \(st)") }
progress("device started")

// Warm-up: wait (max 0.6 s) for real audio from the tap, then mute the apps and take over.
let warmStart = Date()
while !state.tapFlowing && Date().timeIntervalSince(warmStart) < 0.6 {
    if state.calls == 0 && Date().timeIntervalSince(warmStart) > 1.5 { fail("device did not start") }
    usleep(2000)
}
if state.calls == 0 {
    let t = Date(); while state.calls == 0 && Date().timeIntervalSince(t) < 1.0 { usleep(5000) }
    if state.calls == 0 { fail("device did not start") }
}
state.phase = 1
let leadStart = Date()
while state.frame < leadFrames && Date().timeIntervalSince(leadStart) < 0.5 { usleep(500) }
st = setMute(.mutedWhenTapped)
progress("lead \(leadFrames) frames, fade \(fadeInLead); switched to ducking after \(String(format: "%.0f", Date().timeIntervalSince(warmStart) * 1000)) ms (tap flowing: \(state.tapFlowing), set mute: \(st))")
if st != noErr { fail("could not mute apps: \(st)") }

// Watchdog: the timeline must keep advancing. On a stall we exit; the caller replays the alert
// without ducking. No explicit Stop/Destroy: those can block in coreaudiod, and exiting releases
// the private tap and aggregate device immediately.
var lastFrame = -1
var lastMove = Date()
while true {
    if done.wait(timeout: .now() + 0.1) == .success { break }
    // Output switched (AirPods <-> speakers): hand audio back now. If the alert hadn't finished,
    // fail so the caller replays it on the new device without ducking.
    if getID(systemObject, kAudioHardwarePropertyDefaultOutputDevice) != outDev {
        _ = setMute(.unmuted)
        if state.frame >= clipEnd { break }
        fail("output device changed mid-alert")
    }
    let f = state.frame
    if f != lastFrame { lastFrame = f; lastMove = Date() }
    if Date().timeIntervalSince(lastMove) > 0.6 {
        if f >= clipEnd { break } // alert finished; only the fade-up was cut short
        fail("stalled at frame \(f) of \(clipEnd)")
    }
}

// Handback: unmute the apps first, then fade our copy out so there is no gap.
state.phase = 2
_ = setMute(.unmuted)
_ = handedBack.wait(timeout: .now() + 0.25)
progress("done, frames \(state.frame)/\(total), tap peak \(state.peak), buffer \(bufFrames)")
writeStatus(String(format: "played (rate %.0f, tap peak %.3f)", rate, state.peak))
exit(0)
