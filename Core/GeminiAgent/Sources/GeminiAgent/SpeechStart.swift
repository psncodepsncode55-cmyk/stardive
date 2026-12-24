import Foundation

/// Notices from loudness alone that somebody has begun to speak, and keeps the last second of
/// sound so the first word is not lost. Nothing leaves the phone until it does.
public struct SpeechStart {
    /// The room's noise.
    public private(set) var floor: Float = 0.004

    private var recent: [(audio: Data, seconds: Double, loud: Bool)] = []

    public init() {}

    /// Takes 16 kHz 16-bit mono sound. Returns the sound so far once speech has begun.
    public mutating func hear(_ audio: Data, loudness: Float) -> Data? {
        let seconds = Double(audio.count) / 32_000
        let loud = loudness > max(0.015, floor * 3)
        // Falls quickly and rises slowly, so speech does not count as the room's noise.
        let rate = Float(min(1, seconds / (loudness > floor ? 5 : 0.5)))
        floor = min(0.03, max(0.001, floor + (loudness - floor) * rate))

        recent.append((audio, seconds, loud))
        var kept = recent.reduce(0) { $0 + $1.seconds }
        while recent.count > 1, kept - recent[0].seconds >= 1 { kept -= recent.removeFirst().seconds }

        // A quarter of a second of sound within the last 0.6: a click or a knock is shorter.
        var span = 0.0, speech = 0.0
        for part in recent.reversed() {
            guard span < 0.6 else { break }
            span += part.seconds
            if part.loud { speech += part.seconds }
        }
        guard speech >= 0.25 else { return nil }
        defer { recent = [] }
        return recent.reduce(into: Data()) { $0.append($1.audio) }
    }

    /// Forgets the sound so far, for example because it was the phone's own.
    public mutating func forget() { recent = [] }
}
