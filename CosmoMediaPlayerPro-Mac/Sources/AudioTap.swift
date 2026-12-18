import Accelerate
import AudioToolbox
import CoreAudio
import Foundation

/// The macOS counterpart of upstream's AudioBridge.cs: captures what the Mac is playing with a
/// Core Audio process tap (macOS 14.2+, "System Audio Recording" permission) and turns it into
/// the same shape Wallpaper Engine gives web wallpapers - 64 log-spaced bands (40 Hz - 16 kHz)
/// per channel, left then right, ~30 times a second.
///
/// Everything runs on one serial queue (the tap's IO callback and the analysis timer), so the
/// ring buffer needs no lock. Silence is sent long enough to roll the spectrogram empty, then
/// nothing; while the wallpaper is covered the tap is stopped altogether.
final class AudioTap {
    private static let fftSize = 2048, log2n = vDSP_Length(11), bandCount = 64
    private static let freqLo = 40.0, freqHi = 16000.0

    private let post: (String) -> Void
    private let queue = DispatchQueue(label: "cosmo.audio", qos: .userInitiated)
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private var timer: DispatchSourceTimer?
    private var running = false
    private var deviceJSON: String?

    private var sampleRate = 48000.0
    private var ringL = [Float](repeating: 0, count: fftSize * 4)
    private var ringR = [Float](repeating: 0, count: fftSize * 4)
    private var write = 0
    private var silentSince: UInt64 = 0   // uptime (ns) the silence began, 0 while sound plays
    private var bandRanges: [(Int, Int)] = []

    // Analysis buffers, allocated once.
    private let fft = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2))!
    private var hann = [Float](repeating: 0, count: fftSize)
    private var frame = [Float](repeating: 0, count: fftSize)
    private var real = [Float](repeating: 0, count: fftSize / 2)
    private var imag = [Float](repeating: 0, count: fftSize / 2)
    private var mags = [Float](repeating: 0, count: fftSize / 2)

    init(post: @escaping (String) -> Void) {
        self.post = post
        let n = Self.fftSize
        for i in 0..<n { hann[i] = Float(0.5 * (1 - cos(2 * Double.pi * Double(i) / Double(n - 1)))) }
        // A new default output (headphones plugged in, ...) needs a new aggregate device.
        var addr = Self.address(kAudioHardwarePropertyDefaultOutputDevice)
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, queue) { [weak self] _, _ in
            guard let self, self.running else { return }
            self.teardown()
            self.setup()
        }
    }

    func start() { queue.async { if !self.running { self.running = true; self.setup() } } }
    func stop() { queue.async { if self.running { self.running = false; self.teardown() } } }
    func sendDevice() { queue.async { if let d = self.deviceJSON { self.post(d) } } }

    // MARK: Core Audio

    private static func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    }

    private static func get<T>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, _ value: inout T) -> Bool {
        var addr = address(selector)
        var size = UInt32(MemoryLayout<T>.size)
        return withUnsafeMutableBytes(of: &value) { AudioObjectGetPropertyData(object, &addr, 0, nil, &size, $0.baseAddress!) } == noErr
    }

    private static func string(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var value: Unmanaged<CFString>?
        var addr = address(selector)
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(object, &addr, 0, nil, &size, &value) == noErr, let v = value else { return nil }
        return v.takeRetainedValue() as String
    }

    private func fail(_ why: String) {
        log.error("audio: \(why, privacy: .public)")
        deviceJSON = "{\"t\":\"device\",\"name\":\(Json.str("audio capture unavailable: " + why)),\"rate\":0,\"bits\":0,\"channels\":0}"
        post(deviceJSON!)
        teardown()
    }

    private func setup() {
        var output = AudioObjectID(kAudioObjectUnknown)
        guard Self.get(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice, &output),
              let outputUID = Self.string(output, kAudioDevicePropertyDeviceUID) else { return fail("no output device") }
        let name = Self.string(output, kAudioObjectPropertyName) ?? ""

        let tap = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
        tap.uuid = UUID()
        tap.isPrivate = true
        tap.muteBehavior = .unmuted
        guard AudioHardwareCreateProcessTap(tap, &tapID) == noErr else { return fail("could not create the audio tap") }

        var format = AudioStreamBasicDescription()
        guard Self.get(tapID, kAudioTapPropertyFormat, &format), format.mSampleRate > 0 else { return fail("unknown tap format") }
        sampleRate = format.mSampleRate
        bandRanges = Self.ranges(sampleRate: sampleRate)

        let description: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Cosmo spectrum",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outputUID]],
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapDriftCompensationKey: true, kAudioSubTapUIDKey: tap.uuid.uuidString]],
        ]
        guard AudioHardwareCreateAggregateDevice(description as CFDictionary, &aggregateID) == noErr else {
            return fail("could not create the capture device")
        }

        let interleaved = format.mFormatFlags & kAudioFormatFlagIsNonInterleaved == 0
        let channels = Int(format.mChannelsPerFrame)
        let status = AudioDeviceCreateIOProcIDWithBlock(&procID, aggregateID, queue) { [weak self] _, input, _, _, _ in
            self?.consume(input, interleaved: interleaved, channels: channels)
        }
        guard status == noErr, AudioDeviceStart(aggregateID, procID) == noErr else { return fail("could not start capture") }

        deviceJSON = "{\"t\":\"device\",\"name\":\(Json.str(name)),\"rate\":\(Int(sampleRate)),\"bits\":\(format.mBitsPerChannel),\"channels\":\(channels)}"
        post(deviceJSON!)

        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 0.2, repeating: .milliseconds(33), leeway: .milliseconds(5))
        t.setEventHandler { [weak self] in self?.tick() }
        t.resume()
        timer = t
    }

    private func teardown() {
        timer?.cancel(); timer = nil
        if aggregateID != kAudioObjectUnknown {
            AudioDeviceStop(aggregateID, procID)
            if let p = procID { AudioDeviceDestroyIOProcID(aggregateID, p) }
            AudioHardwareDestroyAggregateDevice(aggregateID)
        }
        if tapID != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tapID) }
        procID = nil
        aggregateID = AudioObjectID(kAudioObjectUnknown)
        tapID = AudioObjectID(kAudioObjectUnknown)
    }

    /// The aggregate device's input holds the output device's own inputs first (a USB audio
    /// interface has some, e.g. its microphone channels) and the tap's stream last. The tap
    /// gives Float32 samples, interleaved (one buffer) or not (one buffer per channel).
    private func consume(_ input: UnsafePointer<AudioBufferList>, interleaved: Bool, channels: Int) {
        let list = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        let first = list.count - (interleaved ? 1 : max(1, channels))
        guard first >= 0, let p0 = list[first].mData?.assumingMemoryBound(to: Float.self) else { return }
        let n = ringL.count
        if interleaved {
            let ch = max(1, Int(list[first].mNumberChannels))
            let frames = Int(list[first].mDataByteSize) / (4 * ch)
            for i in 0..<frames {
                ringL[write] = p0[i * ch]
                ringR[write] = ch > 1 ? p0[i * ch + 1] : p0[i * ch]
                write = (write + 1) % n
            }
        } else {
            let p1 = first + 1 < list.count ? list[first + 1].mData?.assumingMemoryBound(to: Float.self) ?? p0 : p0
            let frames = Int(list[first].mDataByteSize) / 4
            for i in 0..<frames {
                ringL[write] = p0[i]
                ringR[write] = p1[i]
                write = (write + 1) % n
            }
        }
    }

    // MARK: analysis

    private static func ranges(sampleRate: Double) -> [(Int, Int)] {
        let binHz = sampleRate / Double(fftSize)
        return (0..<bandCount).map { b in
            let f0 = freqLo * pow(freqHi / freqLo, Double(b) / Double(bandCount))
            let f1 = freqLo * pow(freqHi / freqLo, Double(b + 1) / Double(bandCount))
            let i0 = max(1, Int(floor(f0 / binHz)))
            return (i0, min(fftSize / 2 - 1, max(i0, Int(ceil(f1 / binHz)) - 1)))
        }
    }

    private func tick() {
        // The tap delivers zeros (not nothing) while nothing plays. On Windows a paused player
        // usually keeps its stream open, so silent frames keep coming and the spectrogram keeps
        // rolling. Do the same for 31 s - enough to roll its 420 columns (14 a second, paced in
        // build.sh) empty - then send nothing: a still empty spectrogram looks the same.
        var peakL: Float = 0, peakR: Float = 0
        vDSP_maxmgv(ringL, 1, &peakL, vDSP_Length(ringL.count))
        vDSP_maxmgv(ringR, 1, &peakR, vDSP_Length(ringR.count))
        if max(peakL, peakR) < 1e-5 {
            let now = DispatchTime.now().uptimeNanoseconds
            if silentSince == 0 { silentSince = now }
            if now - silentSince > 31_000_000_000 { return }
        } else { silentSince = 0 }

        let l = bands(ringL), r = bands(ringR)
        var json = "{\"t\":\"audio\",\"d\":["
        json.reserveCapacity(1100)
        for (i, v) in (l + r).enumerated() {
            if i > 0 { json += "," }
            json += String(Float(Int(v * 1000)) / 1000)
        }
        post(json + "]}")
    }

    private func bands(_ ring: [Float]) -> [Float] {
        let n = Self.fftSize, start = (write - n + ring.count) % ring.count
        for i in 0..<n { frame[i] = ring[(start + i) % ring.count] * hann[i] }
        real.withUnsafeMutableBufferPointer { rp in
            imag.withUnsafeMutableBufferPointer { ip in
                var split = DSPSplitComplex(realp: rp.baseAddress!, imagp: ip.baseAddress!)
                frame.withUnsafeBufferPointer { fp in
                    fp.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: n / 2) {
                        vDSP_ctoz($0, 2, &split, 1, vDSP_Length(n / 2))
                    }
                }
                vDSP_fft_zrip(fft, &split, 1, Self.log2n, FFTDirection(FFT_FORWARD))
                vDSP_zvabs(&split, 1, &mags, 1, vDSP_Length(n / 2))
            }
        }
        // vDSP's real FFT is 2x the plain DFT; upstream scales the 1/N-normalised peak by 4
        // (a full-scale sine through a Hann window peaks near 0.25), so: peak * 4 / (2N).
        let scale = Float(2) / Float(n)
        return bandRanges.map { i0, i1 in
            var peak: Float = 0
            for i in i0...i1 where mags[i] > peak { peak = mags[i] }
            return min(1.5, peak * scale)
        }
    }
}
