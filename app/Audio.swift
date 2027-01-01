import AVFoundation
import Foundation

/// Plays the caller and captures the Mac mic, only while a call is active.
final class CallAudio {
    private let link: PhoneLink?
    private let echoCancel: Bool
    private var engine: AVAudioEngine?
    private var player: AVAudioPlayerNode?
    private let lock = NSLock()
    private var queued = 0
    var muted = false
    private var tone: [Int16] = []
    private var micPeak: Int32 = 0
    private var micFrames = 0

    init(link: PhoneLink?, echoCancel: Bool) {
        self.link = link
        self.echoCancel = echoCancel
    }

    func start() {
        stop()
        if echoCancel, startEngine(echoCancel: true) { return }
        if !startEngine(echoCancel: false) { log("No Mac audio: you will not hear the caller and they will not hear you") }
    }

    private func startEngine(echoCancel: Bool) -> Bool {
        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        do {
            if echoCancel { try engine.inputNode.setVoiceProcessingEnabled(true) }
            engine.attach(player)
            engine.connect(player, to: engine.mainMixerNode, format: playFormat)
            let micFormat = engine.inputNode.outputFormat(forBus: 0)
            guard micFormat.sampleRate > 0,
                  let mono = AVAudioFormat(standardFormatWithSampleRate: micFormat.sampleRate, channels: 1),
                  let converter = AVAudioConverter(from: mono, to: callFormat) else {
                log("Mac mic is not available")
                return false
            }
            if echoCancel {
                // The echo canceller fails to start (-10875) with the mixer's default stereo output.
                engine.connect(engine.mainMixerNode, to: engine.outputNode, format: mono)
            }
            engine.inputNode.installTap(onBus: 0, bufferSize: 960, format: micFormat) { [weak self] buffer, _ in
                self?.sendMic(buffer, mono: mono, converter: converter)
            }
            engine.prepare()
            try engine.start()
            player.play()
            self.engine = engine
            self.player = player
            log("Mac audio on (mic \(Int(micFormat.sampleRate)) Hz, \(micFormat.channelCount) ch, echo cancel \(echoCancel ? "on" : "off"))")
            return true
        } catch {
            log("Mac audio FAILED (echo cancel \(echoCancel ? "on" : "off")): \(error)")
            return false
        }
    }

    func stop() {
        engine?.inputNode.removeTap(onBus: 0)
        player?.stop()
        engine?.stop()
        engine = nil
        player = nil
        lock.withLock {
            queued = 0
            tone = []
        }
    }

    private func sendMic(_ buffer: AVAudioPCMBuffer, mono: AVAudioFormat, converter: AVAudioConverter) {
        // Echo cancelling can present extra channels; the first one is the processed voice.
        guard let source = buffer.floatChannelData?[0],
              let input = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: buffer.frameLength) else { return }
        input.frameLength = buffer.frameLength
        input.floatChannelData![0].update(from: source, count: Int(buffer.frameLength))

        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * 16000 / mono.sampleRate) + 32
        guard let output = AVAudioPCMBuffer(pcmFormat: callFormat, frameCapacity: capacity) else { return }
        var used = false
        converter.convert(to: output, error: nil) { _, status in
            status.pointee = used ? .noDataNow : .haveData
            defer { used = true }
            return used ? nil : input
        }
        let samples = UnsafeBufferPointer(start: output.int16ChannelData![0], count: Int(output.frameLength))
        guard !samples.isEmpty else { return }
        let toneSamples = lock.withLock {
            let next = Array(tone.prefix(samples.count))
            tone.removeFirst(next.count)
            return next
        }
        if !toneSamples.isEmpty {
            // Key tones replace the mic for a moment, and still work while muted.
            let padded = toneSamples + [Int16](repeating: 0, count: samples.count - toneSamples.count)
            link?.send("A", padded.withUnsafeBufferPointer { Data(buffer: $0) })
        } else if !muted {
            link?.send("A", Data(buffer: samples))
        }

        micPeak = max(micPeak, samples.map { abs(Int32($0)) }.max() ?? 0)
        micFrames += samples.count
        if micFrames >= 80000 {
            log("  your mic level \(micPeak)")
            micPeak = 0
            micFrames = 0
        }
    }

    /// Queues the standard telephone tone for a key, sent as sound within the call.
    func press(_ key: String) {
        let rows = ["123", "456", "789", "*0#"]
        guard let row = rows.firstIndex(where: { $0.contains(key) }), let index = rows[row].firstIndex(of: Character(key)) else { return }
        let low = [697.0, 770, 852, 941][row]
        let high = [1209.0, 1336, 1477][rows[row].distance(from: rows[row].startIndex, to: index)]
        let samples = (0..<3200).map { i -> Int16 in
            let t = Double(i) * 2 * .pi / 16000
            return Int16((sin(low * t) + sin(high * t)) * 8000)
        }
        lock.withLock { tone += samples + [Int16](repeating: 0, count: 1600) }
    }

    func play(_ data: Data) {
        let count = data.count / 2
        // Skip audio once about 300 ms is waiting, so the delay cannot build up.
        guard let player, count > 0, lock.withLock({ queued }) < 4800,
              let buffer = AVAudioPCMBuffer(pcmFormat: playFormat, frameCapacity: AVAudioFrameCount(count)) else { return }
        buffer.frameLength = AVAudioFrameCount(count)
        let target = buffer.floatChannelData![0]
        data.withUnsafeBytes { bytes in
            for i in 0..<count {
                target[i] = Float(Int16(littleEndian: bytes.loadUnaligned(fromByteOffset: i * 2, as: Int16.self))) / 32768
            }
        }
        lock.withLock { queued += count }
        player.scheduleBuffer(buffer) { [weak self] in
            guard let self else { return }
            self.lock.withLock { self.queued = max(0, self.queued - count) }
        }
    }
}
