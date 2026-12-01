import AVFoundation

/// Noise made sample by sample — nothing to ship, nothing to license. Not louder than ±1.
struct NoiseGenerator {
    enum Color { case white, pink, brown, ticking }

    static let sampleRate = 44_100

    let color: Color
    private var seed: UInt64 = 0x9E37_79B9_7F4A_7C15
    private var brown: Float = 0
    private var pink: (Float, Float, Float) = (0, 0, 0)
    private var position = 0

    init(_ color: Color) { self.color = color }

    /// Even over −1…1. Its own generator: the system's one may wait, and this runs on the audio thread.
    private mutating func white() -> Float {
        seed ^= seed << 13
        seed ^= seed >> 7
        seed ^= seed << 17
        return Float(Int64(bitPattern: seed) >> 40) / Float(1 << 23)
    }

    mutating func next() -> Float {
        let white = white()
        switch color {
        case .white:
            return white * 0.2
        case .pink: // Paul Kellet's three filters: each octave as loud as the next, softer on the ear than white
            pink.0 = 0.99765 * pink.0 + white * 0.0990460
            pink.1 = 0.96300 * pink.1 + white * 0.2965164
            pink.2 = 0.57000 * pink.2 + white * 1.0526913
            return max(-1, min(1, (pink.0 + pink.1 + pink.2 + white * 0.1848) * 0.06))
        case .brown: // each sample a small step from the last one: a low rumble; the division pulls it back to zero
            brown = (brown + 0.02 * white) / 1.02
            return max(-1, min(1, brown * 3.5))
        case .ticking: // a short click once a second
            position = (position + 1) % Self.sampleRate
            return position < 1_200 ? white * 0.6 * exp(-Float(position) / 180) : 0
        }
    }
}

/// The sound under a focus: noise made here, or a recording from the bundle played in a loop.
@MainActor
final class FocusSound {
    enum Kind: String, CaseIterable, Identifiable {
        case off, white, pink, brown, ticking, rain, stream, cafe

        var id: String { rawValue }

        var title: String {
            switch self {
            case .off: "Off"
            case .white: "White noise"
            case .pink: "Pink noise"
            case .brown: "Brown noise"
            case .ticking: "Ticking"
            case .rain: "Rain"
            case .stream: "Stream"
            case .cafe: "Coffee shop"
            }
        }

        fileprivate var noise: NoiseGenerator.Color? {
            switch self {
            case .white: .white
            case .pink: .pink
            case .brown: .brown
            case .ticking: .ticking
            default: nil
            }
        }

        /// The recording in the bundle (Resources/Sounds, all CC0 — see its README).
        var recording: URL? {
            noise == nil && self != .off ? Bundle.main.url(forResource: rawValue, withExtension: "m4a") : nil
        }
    }

    private let engine = AVAudioEngine()
    private var node: AVAudioNode?
    private var playing = Kind.off

    var volume: Double = 0.5 {
        didSet { engine.mainMixerNode.outputVolume = Float(volume) }
    }

    init() {
        // Headphones plugged in or pulled out stop the engine; the focus goes on, so the sound does too.
        NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.node != nil else { return }
                try? self.engine.start()
            }
        }
    }

    func play(_ kind: Kind) {
        guard kind != playing else { return }
        stop()
        playing = kind
        if let color = kind.noise {
            attach(Self.noiseNode(color), format: Self.noiseFormat)
        } else if let url = kind.recording {
            // Decoding a minute of AAC takes a moment: not on the main thread.
            Task {
                guard let buffer = await Task.detached(operation: { Self.buffer(of: url) }).value?.buffer,
                      playing == kind else { return } // another sound was picked meanwhile
                loop(buffer)
            }
        }
    }

    func stop() {
        playing = .off
        guard let node else { return }
        engine.stop()
        engine.detach(node)
        self.node = nil
    }

    /// Its own function: called from a task, `scheduleBuffer` would be the variant that waits for the end — and a loop has none.
    private func loop(_ buffer: AVAudioPCMBuffer) {
        let player = AVAudioPlayerNode()
        attach(player, format: buffer.format)
        player.scheduleBuffer(buffer, at: nil, options: .loops)
        player.play()
    }

    private func attach(_ node: AVAudioNode, format: AVAudioFormat?) {
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
        engine.mainMixerNode.outputVolume = Float(volume)
        self.node = node
        try? engine.start()
    }

    nonisolated static var noiseFormat: AVAudioFormat? {
        AVAudioFormat(standardFormatWithSampleRate: Double(NoiseGenerator.sampleRate), channels: 1)
    }

    /// Not on the main actor: the block runs on the audio thread, and a closure made on the main actor is checked
    /// to run there — it would stop the app at the first sample.
    nonisolated static func noiseNode(_ color: NoiseGenerator.Color) -> AVAudioSourceNode {
        nonisolated(unsafe) var generator = NoiseGenerator(color)
        return AVAudioSourceNode(format: noiseFormat!) { _, _, frameCount, audioBufferList -> OSStatus in
            for buffer in UnsafeMutableAudioBufferListPointer(audioBufferList) {
                let samples = UnsafeMutableBufferPointer<Float>(buffer)
                for frame in 0..<Int(frameCount) { samples[frame] = generator.next() }
            }
            return noErr
        }
    }

    /// A decoded recording on its way to the main thread: made on one thread, then handed over and left alone.
    private struct Decoded: @unchecked Sendable {
        let buffer: AVAudioPCMBuffer
    }

    nonisolated private static func buffer(of url: URL) -> Decoded? {
        guard let file = try? AVAudioFile(forReading: url),
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)),
              (try? file.read(into: buffer)) != nil else { return nil }
        return Decoded(buffer: buffer)
    }
}
