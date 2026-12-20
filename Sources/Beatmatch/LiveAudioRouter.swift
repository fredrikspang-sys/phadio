#if os(macOS)
import AudioToolbox
import CoreAudio
import Darwin
import Foundation
import BeatmatchEngine
import BeatmatchRB

public struct CoreAudioOutputDevice: Identifiable, Hashable, Sendable {
    public let id: AudioDeviceID
    public let uid: String
    public let name: String
    public let outputChannels: Int
    public let sampleRate: Double

    public var stereoPairs: [StereoChannelPair] {
        let pairCount = outputChannels / 2
        guard pairCount > 0 else { return [] }
        return (0..<pairCount).map { StereoChannelPair(leftIndex: $0 * 2, rightIndex: $0 * 2 + 1) }
    }
}

public struct StereoChannelPair: Identifiable, Hashable, Sendable {
    public let leftIndex: Int
    public let rightIndex: Int

    public var id: Int { leftIndex }
    public var label: String { "\(leftIndex + 1)–\(rightIndex + 1)" }
}

/// Lock-free Single-Producer Single-Consumer stereo Float32 ring buffer.
/// Pre-allocated, zero heap allocations and zero locks on audio threads.
/// Strict SPSC ownership: producer writes only writePos; consumer writes only readPos.
/// Uses C++11 acquire/release atomics via BeatmatchRB.
final class SPSCStereoRingBuffer {
    private let capacity: Int64   // Must be power of 2
    private let mask: Int64
    private let bufL: UnsafeMutablePointer<Float>
    private let bufR: UnsafeMutablePointer<Float>
    private let writePosPtr: UnsafeMutablePointer<Int64>
    private let readPosPtr: UnsafeMutablePointer<Int64>
    private var lastL: Float = 0
    private var lastR: Float = 0

    init(capacityPowerOfTwo: Int = 16384) {
        self.capacity = Int64(capacityPowerOfTwo)
        self.mask = Int64(capacityPowerOfTwo - 1)
        self.bufL = .allocate(capacity: capacityPowerOfTwo)
        self.bufR = .allocate(capacity: capacityPowerOfTwo)
        self.bufL.initialize(repeating: 0, count: capacityPowerOfTwo)
        self.bufR.initialize(repeating: 0, count: capacityPowerOfTwo)
        self.writePosPtr = .allocate(capacity: 1)
        self.readPosPtr = .allocate(capacity: 1)
        self.writePosPtr.initialize(to: 0)
        self.readPosPtr.initialize(to: 0)
    }

    deinit {
        bufL.deallocate()
        bufR.deallocate()
        writePosPtr.deallocate()
        readPosPtr.deallocate()
    }

    /// Call only when both audio units are stopped.
    func reset() {
        bm_atomic_store_i64(writePosPtr, 0)
        bm_atomic_store_i64(readPosPtr, 0)
        lastL = 0
        lastR = 0
    }

    @inline(__always)
    func write(left: UnsafePointer<Float>, right: UnsafePointer<Float>, count: Int) {
        guard count > 0 else { return }
        let w = bm_atomic_load_i64(writePosPtr)
        let r = bm_atomic_load_i64(readPosPtr)
        let used = max(0, w &- r)
        let free = max(0, capacity - used)
        // Producer never mutates readPos; if ring is full, write only what fits.
        let toWrite = min(Int64(count), free)
        guard toWrite > 0 else { return }
        var idx = w
        for i in 0..<Int(toWrite) {
            let slot = Int(idx & mask)
            bufL[slot] = left[i]
            bufR[slot] = right[i]
            idx = idx &+ 1
        }
        bm_atomic_store_i64(writePosPtr, idx)
    }

    @inline(__always)
    func read(left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>, count: Int) {
        guard count > 0 else { return }
        var r = bm_atomic_load_i64(readPosPtr)
        let w = bm_atomic_load_i64(writePosPtr)
        let avail = max(0, w &- r)

        // Consumer-only clock-domain drift trim if Cue clock runs slightly slower than Master
        if avail > 4096 {
            let skip = avail - 1024
            r = r &+ skip
        }

        let toCopy = Int(min(Int64(count), max(0, w &- r)))
        for i in 0..<toCopy {
            let slot = Int(r & mask)
            let sL = bufL[slot]
            let sR = bufR[slot]
            left[i] = sL
            right[i] = sR
            lastL = sL
            lastR = sR
            r = r &+ 1
        }
        if toCopy < count {
            // Underrun: smooth exponential decay to silence so separate clock domains never pop
            var curL = lastL
            var curR = lastR
            for i in toCopy..<count {
                curL *= 0.90
                curR *= 0.90
                left[i] = curL
                right[i] = curR
            }
            lastL = curL
            lastR = curR
        }
        bm_atomic_store_i64(readPosPtr, r)
    }
}

/// CoreAudio dual-output router:
/// 1) Single multi-channel device (4+ ch) with Master + Cue stereo channel pairs, OR
/// 2) Two separate stereo output devices (Master AudioUnit + lock-free SPSC Cue AudioUnit), OR
/// 3) Single stereo Master device (Cue silent; NO split mono).
final class LiveAudioRouter {
    enum RoutingMode: Equatable {
        case masterOnly
        case multiChannelSingleDevice(masterPair: StereoChannelPair, cuePair: StereoChannelPair)
        case dualSeparateDevices
    }

    let engine: LiveMixerEngine
    let recorder: LiveWavRecorder
    private var masterUnit: AudioUnit?
    private var cueUnit: AudioUnit?
    private var isRunning: Bool = false

    private(set) var activeMode: RoutingMode = .masterOnly
    private(set) var activeSampleRate: Double = 48000.0
    private var activeMultiChannelCount: Int = 2
    private var activeMasterPair = StereoChannelPair(leftIndex: 0, rightIndex: 1)
    private var activeCuePair = StereoChannelPair(leftIndex: 2, rightIndex: 3)

    // Pre-allocated scratch buffers for audio callbacks (zero alloc on IOProc)
    private let maxCallbackFrames = 4096
    private let tmpMasterL: UnsafeMutablePointer<Float>
    private let tmpMasterR: UnsafeMutablePointer<Float>
    private let tmpCueL: UnsafeMutablePointer<Float>
    private let tmpCueR: UnsafeMutablePointer<Float>
    // Dedicated scratch buffers for Cue IOProc thread (never touched by Master IOProc)
    private let cueOutL: UnsafeMutablePointer<Float>
    private let cueOutR: UnsafeMutablePointer<Float>
    private let cueRing = SPSCStereoRingBuffer(capacityPowerOfTwo: 16384)

    var onDevicesChanged: (() -> Void)?
    private var deviceListenerBlock: AudioObjectPropertyListenerBlock?

    init(engine: LiveMixerEngine, recorder: LiveWavRecorder) {
        self.engine = engine
        self.recorder = recorder
        self.tmpMasterL = .allocate(capacity: maxCallbackFrames)
        self.tmpMasterR = .allocate(capacity: maxCallbackFrames)
        self.tmpCueL = .allocate(capacity: maxCallbackFrames)
        self.tmpCueR = .allocate(capacity: maxCallbackFrames)
        self.cueOutL = .allocate(capacity: maxCallbackFrames)
        self.cueOutR = .allocate(capacity: maxCallbackFrames)
        self.tmpMasterL.initialize(repeating: 0, count: maxCallbackFrames)
        self.tmpMasterR.initialize(repeating: 0, count: maxCallbackFrames)
        self.tmpCueL.initialize(repeating: 0, count: maxCallbackFrames)
        self.tmpCueR.initialize(repeating: 0, count: maxCallbackFrames)
        self.cueOutL.initialize(repeating: 0, count: maxCallbackFrames)
        self.cueOutR.initialize(repeating: 0, count: maxCallbackFrames)
        installHotPlugListener()
    }

    deinit {
        stop()
        removeHotPlugListener()
        tmpMasterL.deallocate()
        tmpMasterR.deallocate()
        tmpCueL.deallocate()
        tmpCueR.deallocate()
        cueOutL.deallocate()
        cueOutR.deallocate()
    }

    // MARK: - CoreAudio Device Enumeration

    static func enumerateOutputDevices() -> [CoreAudioOutputDevice] {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &dataSize) == noErr,
              dataSize > 0 else {
            return []
        }
        let count = Int(dataSize) / MemoryLayout<AudioDeviceID>.size
        var deviceIDs = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &dataSize, &deviceIDs) == noErr else {
            return []
        }

        var devices: [CoreAudioOutputDevice] = []
        for devID in deviceIDs {
            let outCh = outputChannelCount(for: devID)
            guard outCh > 0 else { continue }
            let name = stringProperty(kAudioObjectPropertyName, for: devID) ?? "Ukjent lydenhet (\(devID))"
            let uid = stringProperty(kAudioDevicePropertyDeviceUID, for: devID) ?? "\(devID)"
            let sr = nominalSampleRate(for: devID) ?? 48000.0
            devices.append(CoreAudioOutputDevice(
                id: devID,
                uid: uid,
                name: name,
                outputChannels: outCh,
                sampleRate: sr
            ))
        }
        return devices
    }

    static func defaultOutputDeviceID() -> AudioDeviceID? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var devID: AudioDeviceID = 0
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &devID) == noErr,
              devID != kAudioObjectUnknown else {
            return nil
        }
        return devID
    }

    private static func outputChannelCount(for deviceID: AudioDeviceID) -> Int {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &addr, 0, nil, &size) == noErr,
              size >= UInt32(MemoryLayout<AudioBufferList>.size) else {
            return 0
        }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, raw) == noErr else {
            return 0
        }
        let listPtr = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        var channels = 0
        for buf in listPtr {
            channels += Int(buf.mNumberChannels)
        }
        return channels
    }

    private static func stringProperty(_ selector: AudioObjectPropertySelector, for deviceID: AudioDeviceID) -> String? {
        var addr = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var cfStr: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &cfStr)
        guard status == noErr, let str = cfStr?.takeRetainedValue() else { return nil }
        return str as String
    }

    private static func nominalSampleRate(for deviceID: AudioDeviceID) -> Double? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var sr: Float64 = 0
        var size = UInt32(MemoryLayout<Float64>.size)
        guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &sr) == noErr, sr > 0 else {
            return nil
        }
        return sr
    }

    private static func setBufferFrameSize(_ frames: UInt32, for deviceID: AudioDeviceID) {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyBufferFrameSize,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var val = frames
        _ = AudioObjectSetPropertyData(deviceID, &addr, 0, nil, UInt32(MemoryLayout<UInt32>.size), &val)
    }

    // MARK: - Hot-Plug Listener

    private func installHotPlugListener() {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            DispatchQueue.main.async {
                self?.onDevicesChanged?()
            }
        }
        deviceListenerBlock = block
        _ = AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, DispatchQueue.main, block)
    }

    private func removeHotPlugListener() {
        guard let block = deviceListenerBlock else { return }
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        _ = AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, DispatchQueue.main, block)
        deviceListenerBlock = nil
    }

    // MARK: - Start / Stop Routing

    func start(
        masterDevice: CoreAudioOutputDevice,
        cueDevice: CoreAudioOutputDevice?,
        masterPair: StereoChannelPair,
        cuePair: StereoChannelPair,
        bufferFrames: UInt32
    ) throws {
        stop()

        let sr = masterDevice.sampleRate > 0 ? masterDevice.sampleRate : 48000.0
        activeSampleRate = sr
        engine.setSampleRate(sr)
        cueRing.reset()

        Self.setBufferFrameSize(bufferFrames, for: masterDevice.id)

        if let cueDev = cueDevice, cueDev.id == masterDevice.id {
            if masterDevice.outputChannels >= 4 && masterPair != cuePair {
                activeMode = .multiChannelSingleDevice(masterPair: masterPair, cuePair: cuePair)
                activeMultiChannelCount = masterDevice.outputChannels
                activeMasterPair = masterPair
                activeCuePair = cuePair
                masterUnit = try createHALOutputUnit(
                    deviceID: masterDevice.id,
                    channels: masterDevice.outputChannels,
                    sampleRate: sr,
                    callback: multiChannelRenderCallback
                )
                try startUnit(masterUnit!)
            } else {
                // Single stereo device with same device selected: Master only (NO split mono!)
                activeMode = .masterOnly
                masterUnit = try createHALOutputUnit(
                    deviceID: masterDevice.id,
                    channels: 2,
                    sampleRate: sr,
                    callback: masterRenderCallback
                )
                try startUnit(masterUnit!)
            }
        } else if let cueDev = cueDevice, cueDev.outputChannels >= 2 {
            activeMode = .dualSeparateDevices
            Self.setBufferFrameSize(bufferFrames, for: cueDev.id)
            masterUnit = try createHALOutputUnit(
                deviceID: masterDevice.id,
                channels: 2,
                sampleRate: sr,
                callback: masterRenderCallback
            )
            // Feed Cue HALOutput AU at Master's sample rate (sr) so CoreAudio's built-in SRC
            // seamlessly converts if the Cue device has a different hardware nominal rate.
            do {
                cueUnit = try createHALOutputUnit(
                    deviceID: cueDev.id,
                    channels: 2,
                    sampleRate: sr,
                    callback: cueRenderCallback
                )
                try startUnit(masterUnit!)
                try startUnit(cueUnit!)
            } catch {
                stop()
                throw error
            }
        } else {
            activeMode = .masterOnly
            masterUnit = try createHALOutputUnit(
                deviceID: masterDevice.id,
                channels: 2,
                sampleRate: sr,
                callback: masterRenderCallback
            )
            try startUnit(masterUnit!)
        }
        isRunning = true
    }

    func stop() {
        if let u = cueUnit {
            AudioOutputUnitStop(u)
            AudioUnitUninitialize(u)
            AudioComponentInstanceDispose(u)
            cueUnit = nil
        }
        if let u = masterUnit {
            AudioOutputUnitStop(u)
            AudioUnitUninitialize(u)
            AudioComponentInstanceDispose(u)
            masterUnit = nil
        }
        cueRing.reset()
        isRunning = false
    }

    private func createHALOutputUnit(
        deviceID: AudioDeviceID,
        channels: Int,
        sampleRate: Double,
        callback: AURenderCallback
    ) throws -> AudioUnit {
        var desc = AudioComponentDescription(
            componentType: kAudioUnitType_Output,
            componentSubType: kAudioUnitSubType_HALOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0
        )
        guard let comp = AudioComponentFindNext(nil, &desc) else {
            throw PlanError("Fant ikke CoreAudio HALOutput-komponent.")
        }
        var unit: AudioUnit?
        let openStatus = AudioComponentInstanceNew(comp, &unit)
        guard openStatus == noErr, let au = unit else {
            throw PlanError("Kunne ikke opprette HALOutput AudioUnit (\(openStatus)).")
        }

        // Enable output on bus 0, disable input on bus 1
        var enableOut: UInt32 = 1
        var disableIn: UInt32 = 0
        _ = AudioUnitSetProperty(au, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, &enableOut, UInt32(MemoryLayout<UInt32>.size))
        _ = AudioUnitSetProperty(au, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, &disableIn, UInt32(MemoryLayout<UInt32>.size))

        var devID = deviceID
        let devStatus = AudioUnitSetProperty(au, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &devID, UInt32(MemoryLayout<AudioDeviceID>.size))
        guard devStatus == noErr else {
            AudioComponentInstanceDispose(au)
            throw PlanError("Kunne ikke velge lydenhet \(deviceID) (\(devStatus)).")
        }

        // Non-interleaved Float32 at native sample rate
        var asbd = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved,
            mBytesPerPacket: UInt32(MemoryLayout<Float32>.size),
            mFramesPerPacket: 1,
            mBytesPerFrame: UInt32(MemoryLayout<Float32>.size),
            mChannelsPerFrame: UInt32(max(2, channels)),
            mBitsPerChannel: 32,
            mReserved: 0
        )
        let fmtStatus = AudioUnitSetProperty(au, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &asbd, UInt32(MemoryLayout<AudioStreamBasicDescription>.size))
        guard fmtStatus == noErr else {
            AudioComponentInstanceDispose(au)
            throw PlanError("Kunne ikke sette lydformat for enhet \(deviceID) (\(fmtStatus)).")
        }

        // For multi-channel devices (4+ ch), set explicit 1:1 hardware channel map so Master and Cue
        // stereo pairs deterministically reach their selected physical output channels.
        if channels >= 4 {
            var chMap = (0..<channels).map { Int32($0) }
            _ = chMap.withUnsafeMutableBufferPointer { buf in
                AudioUnitSetProperty(
                    au,
                    kAudioOutputUnitProperty_ChannelMap,
                    kAudioUnitScope_Output,
                    0,
                    buf.baseAddress,
                    UInt32(buf.count * MemoryLayout<Int32>.size)
                )
            }
        }

        var cbStruct = AURenderCallbackStruct(
            inputProc: callback,
            inputProcRefCon: Unmanaged.passUnretained(self).toOpaque()
        )
        let cbStatus = AudioUnitSetProperty(au, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &cbStruct, UInt32(MemoryLayout<AURenderCallbackStruct>.size))
        guard cbStatus == noErr else {
            AudioComponentInstanceDispose(au)
            throw PlanError("Kunne ikke registrere render-callback (\(cbStatus)).")
        }

        let initStatus = AudioUnitInitialize(au)
        guard initStatus == noErr else {
            AudioComponentInstanceDispose(au)
            throw PlanError("AudioUnitInitialize feilet (\(initStatus)).")
        }
        return au
    }

    private func startUnit(_ unit: AudioUnit) throws {
        let status = AudioOutputUnitStart(unit)
        guard status == noErr else {
            throw PlanError("AudioOutputUnitStart feilet (\(status)).")
        }
    }

    // MARK: - Render Callback Implementations

    fileprivate func renderMaster(ioData: UnsafeMutablePointer<AudioBufferList>, frameCount: Int) {
        let abl = UnsafeMutableAudioBufferListPointer(ioData)
        var offset = 0
        while offset < frameCount {
            let n = min(frameCount - offset, maxCallbackFrames)
            engine.renderBlock(
                frameCount: n,
                masterL: tmpMasterL,
                masterR: tmpMasterR,
                cueL: tmpCueL,
                cueR: tmpCueR
            )

            recorder.enqueue(left: tmpMasterL, right: tmpMasterR, frameCount: n)
            if activeMode == .dualSeparateDevices {
                cueRing.write(left: tmpCueL, right: tmpCueR, count: n)
            }

            if abl.count >= 2,
               let dstL = abl[0].mData?.assumingMemoryBound(to: Float.self),
               let dstR = abl[1].mData?.assumingMemoryBound(to: Float.self) {
                dstL.advanced(by: offset).update(from: tmpMasterL, count: n)
                dstR.advanced(by: offset).update(from: tmpMasterR, count: n)
            } else if abl.count == 1, let dst = abl[0].mData?.assumingMemoryBound(to: Float.self) {
                let ch = Int(abl[0].mNumberChannels)
                if ch >= 2 {
                    for i in 0..<n {
                        let idx = (offset + i) * ch
                        dst[idx] = tmpMasterL[i]
                        dst[idx + 1] = tmpMasterR[i]
                    }
                } else {
                    for i in 0..<n {
                        dst[offset + i] = 0.5 * (tmpMasterL[i] + tmpMasterR[i])
                    }
                }
            }
            offset += n
        }
    }

    fileprivate func renderCue(ioData: UnsafeMutablePointer<AudioBufferList>, frameCount: Int) {
        let abl = UnsafeMutableAudioBufferListPointer(ioData)
        var offset = 0
        while offset < frameCount {
            let n = min(frameCount - offset, maxCallbackFrames)
            cueRing.read(left: cueOutL, right: cueOutR, count: n)

            if abl.count >= 2,
               let dstL = abl[0].mData?.assumingMemoryBound(to: Float.self),
               let dstR = abl[1].mData?.assumingMemoryBound(to: Float.self) {
                dstL.advanced(by: offset).update(from: cueOutL, count: n)
                dstR.advanced(by: offset).update(from: cueOutR, count: n)
            } else if abl.count == 1, let dst = abl[0].mData?.assumingMemoryBound(to: Float.self) {
                let ch = Int(abl[0].mNumberChannels)
                if ch >= 2 {
                    for i in 0..<n {
                        let idx = (offset + i) * ch
                        dst[idx] = cueOutL[i]
                        dst[idx + 1] = cueOutR[i]
                    }
                } else {
                    for i in 0..<n {
                        dst[offset + i] = 0.5 * (cueOutL[i] + cueOutR[i])
                    }
                }
            }
            offset += n
        }
    }

    fileprivate func renderMultiChannel(ioData: UnsafeMutablePointer<AudioBufferList>, frameCount: Int) {
        let abl = UnsafeMutableAudioBufferListPointer(ioData)

        // Zero all channels first
        for buf in abl {
            if let ptr = buf.mData {
                memset(ptr, 0, Int(buf.mDataByteSize))
            }
        }

        var offset = 0
        while offset < frameCount {
            let n = min(frameCount - offset, maxCallbackFrames)
            engine.renderBlock(
                frameCount: n,
                masterL: tmpMasterL,
                masterR: tmpMasterR,
                cueL: tmpCueL,
                cueR: tmpCueR
            )

            recorder.enqueue(left: tmpMasterL, right: tmpMasterR, frameCount: n)
            // Write Master L/R to chosen stereo pair and Cue L/R to chosen stereo pair
            if activeMasterPair.leftIndex < abl.count,
               activeMasterPair.rightIndex < abl.count,
               let mL = abl[activeMasterPair.leftIndex].mData?.assumingMemoryBound(to: Float.self),
               let mR = abl[activeMasterPair.rightIndex].mData?.assumingMemoryBound(to: Float.self) {
                mL.advanced(by: offset).update(from: tmpMasterL, count: n)
                mR.advanced(by: offset).update(from: tmpMasterR, count: n)
            }
            if activeCuePair.leftIndex < abl.count,
               activeCuePair.rightIndex < abl.count,
               let cL = abl[activeCuePair.leftIndex].mData?.assumingMemoryBound(to: Float.self),
               let cR = abl[activeCuePair.rightIndex].mData?.assumingMemoryBound(to: Float.self) {
                cL.advanced(by: offset).update(from: tmpCueL, count: n)
                cR.advanced(by: offset).update(from: tmpCueR, count: n)
            }
            offset += n
        }
    }
}

private func masterRenderCallback(
    inRefCon: UnsafeMutableRawPointer,
    ioActionFlags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
    inTimeStamp: UnsafePointer<AudioTimeStamp>,
    inBusNumber: UInt32,
    inNumberFrames: UInt32,
    ioData: UnsafeMutablePointer<AudioBufferList>?
) -> OSStatus {
    guard let ioData else { return noErr }
    let router = Unmanaged<LiveAudioRouter>.fromOpaque(inRefCon).takeUnretainedValue()
    router.renderMaster(ioData: ioData, frameCount: Int(inNumberFrames))
    return noErr
}

private func cueRenderCallback(
    inRefCon: UnsafeMutableRawPointer,
    ioActionFlags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
    inTimeStamp: UnsafePointer<AudioTimeStamp>,
    inBusNumber: UInt32,
    inNumberFrames: UInt32,
    ioData: UnsafeMutablePointer<AudioBufferList>?
) -> OSStatus {
    guard let ioData else { return noErr }
    let router = Unmanaged<LiveAudioRouter>.fromOpaque(inRefCon).takeUnretainedValue()
    router.renderCue(ioData: ioData, frameCount: Int(inNumberFrames))
    return noErr
}

private func multiChannelRenderCallback(
    inRefCon: UnsafeMutableRawPointer,
    ioActionFlags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
    inTimeStamp: UnsafePointer<AudioTimeStamp>,
    inBusNumber: UInt32,
    inNumberFrames: UInt32,
    ioData: UnsafeMutablePointer<AudioBufferList>?
) -> OSStatus {
    guard let ioData else { return noErr }
    let router = Unmanaged<LiveAudioRouter>.fromOpaque(inRefCon).takeUnretainedValue()
    router.renderMultiChannel(ioData: ioData, frameCount: Int(inNumberFrames))
    return noErr
}
#endif
