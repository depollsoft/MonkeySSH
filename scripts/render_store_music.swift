// Writes the music of a store video, for scripts/generate_store_demo_videos.py. Every sound is made
// here from sines, saws and noise, so there is nothing to license.
//
// Usage: render_store_music <score.json>
//
// The score says when scenes start and when the app is tapped, in beats. The track follows it: a
// groove with bongos, for the monkey, a build-up while the deploy waits for an answer, a drop on the
// tap that gives it, and a second one on the Enter that leaves Vim.
import Foundation

struct Score: Decodable {
    struct Scene: Decodable {
        let name: String
        let start: Double, hit: Double
    }

    /// Seconds.
    let beat: Double, length: Double
    let scenes: [Scene]
    /// The beat of the last chord, which rings out.
    let end: Double
    /// Seconds at which a note pops up.
    let pops: [Double]
    let output: String
}

let rate = 48000.0

// MARK: - Sound sources

/// Noise that is the same on every run.
struct Noise {
    var state: UInt64 = 0x9E37_79B9_7F4A_7C15

    mutating func next() -> Double {
        state ^= state << 13
        state ^= state >> 7
        state ^= state << 17
        return Double(Int64(bitPattern: state)) / Double(Int64.max)
    }
}

/// A saw without the harsh aliasing of a plain ramp.
struct Saw {
    var phase: Double

    mutating func next(_ frequency: Double) -> Double {
        let step = frequency / rate
        phase += step
        if phase >= 1 { phase -= 1 }
        var value = 2 * phase - 1
        if phase < step {
            let x = phase / step
            value -= x + x - x * x - 1
        } else if phase > 1 - step {
            let x = (phase - 1) / step
            value -= x * x + x + x + 1
        }
        return value
    }
}

/// A state-variable filter, whose cutoff can move with every sample.
struct Filter {
    enum Kind { case low, band, high }
    let kind: Kind
    var first = 0.0, second = 0.0

    init(_ kind: Kind) { self.kind = kind }

    mutating func next(_ input: Double, _ cutoff: Double, _ resonance: Double = 0.7) -> Double {
        let g = tan(.pi * min(cutoff, rate * 0.45) / rate), k = 1 / resonance
        let a1 = 1 / (1 + g * (g + k)), a2 = g * a1, a3 = g * a2
        let rest = input - second
        let band = a1 * first + a2 * rest
        let low = second + a2 * first + a3 * rest
        first = 2 * band - first
        second = 2 * low - second
        switch kind {
        case .low: return low
        case .band: return band * k
        case .high: return input - k * band - low
        }
    }
}

func pitch(_ note: Int) -> Double { 440 * pow(2, Double(note - 69) / 12) }

func sound(_ seconds: Double, _ sample: (Double) -> Double) -> [Double] {
    (0 ..< Int(seconds * rate)).map { sample(Double($0) / rate) }
}

@MainActor var noise = Noise()

@MainActor
enum Kit {
    static let kick: [Double] = {
        var phase = 0.0
        return sound(0.45) { t in
            phase += (47 + 170 * exp(-t / 0.026) + 40 * exp(-t / 0.09)) / rate
            let body = sin(2 * .pi * phase) * exp(-t / 0.17) * min(1, t / 0.0008)
            return tanh(2.4 * (body + noise.next() * exp(-t / 0.0025) * 0.35))
        }
    }()

    static let clap: [Double] = {
        var band = Filter(.band), high = Filter(.high)
        return sound(0.34) { t in
            let bursts = [0, 0.011, 0.023].reduce(0) { $0 + (t >= $1 ? exp(-(t - $1) / 0.0055) : 0) }
            let tail = t > 0.03 ? exp(-(t - 0.03) / 0.075) * 0.75 : 0
            let hiss = high.next(band.next(noise.next(), 1900, 0.8), 700)
            return hiss * (bursts + tail) * 1.5 + sin(2 * .pi * 195 * t) * exp(-t / 0.05) * 0.45
        }
    }()

    static let hat = metal(0.06, 0.02, 8200)
    static let openHat = metal(0.28, 0.09, 7200)
    static let crash = metal(2.2, 0.55, 4200)
    static let bongoHigh = bongo(405, 0.075), bongoLow = bongo(268, 0.12), bongoSlap = bongo(430, 0.03, slap: 0.9)

    static let cowbell: [Double] = {
        var band = Filter(.band)
        return sound(0.3) { t in
            func square(_ f: Double) -> Double { sin(2 * .pi * f * t) + sin(6 * .pi * f * t) / 3 + sin(10 * .pi * f * t) / 5 }
            return band.next(square(587) + square(845), 1500, 1.2) * exp(-t / 0.055) * min(1, t / 0.0006)
        }
    }()

    static let tick: [Double] = sound(0.05) { t in
        (sin(2 * .pi * 2300 * t) + noise.next() * 0.4) * exp(-t / 0.006)
    }

    /// The low hit under a drop.
    static let boom: [Double] = {
        var phase = 0.0
        return sound(1.6) { t in
            phase += (36 + 60 * exp(-t / 0.12)) / rate
            return tanh(1.8 * sin(2 * .pi * phase)) * exp(-t / 0.42) * min(1, t / 0.002)
        }
    }()

    /// A note popping up on screen.
    static let pop: [Double] = {
        var phase = 0.0
        return sound(0.12) { t in
            phase += (480 + 900 * min(1, t / 0.045)) / rate
            return sin(2 * .pi * phase) * exp(-t / 0.028) * min(1, t / 0.002)
        }
    }()

    private static func metal(_ seconds: Double, _ decay: Double, _ cutoff: Double) -> [Double] {
        var high = Filter(.high)
        return sound(seconds) { t in
            let ring = [3170.0, 4710, 6230, 8110].reduce(0) { $0 + (sin(2 * .pi * $1 * t) > 0 ? 0.12 : -0.12) }
            return high.next(noise.next() + ring, cutoff) * exp(-t / decay) * min(1, t / 0.0005)
        }
    }

    private static func bongo(_ frequency: Double, _ decay: Double, slap: Double = 0.25) -> [Double] {
        var phase = 0.0
        var band = Filter(.band)
        return sound(0.4) { t in
            phase += frequency * (1 + 0.16 * exp(-t / 0.012)) / rate
            let skin = sin(2 * .pi * phase) + 0.35 * sin(2 * .pi * phase * 1.59) * exp(-t / (decay * 0.4))
            return skin * exp(-t / decay) * min(1, t / 0.0007) + band.next(noise.next(), 2600, 0.9) * exp(-t / 0.007) * slap
        }
    }
}

// MARK: - Mixing

/// A stereo track.
struct Track {
    var left: [Double], right: [Double]

    init(_ count: Int) {
        left = Array(repeating: 0, count: count)
        right = left
    }

    /// `pan` goes from -1, left, to 1.
    mutating func add(_ sound: [Double], at seconds: Double, _ gain: Double, pan: Double = 0) {
        let start = Int(seconds * rate)
        let l = gain * cos((pan + 1) * .pi / 4) * 2.0.squareRoot(), r = gain * sin((pan + 1) * .pi / 4) * 2.0.squareRoot()
        for (index, sample) in sound.enumerated() where start + index >= 0 && start + index < left.count {
            left[start + index] += sample * l
            right[start + index] += sample * r
        }
    }

    mutating func add(_ other: Track, _ gain: Double = 1) {
        for index in left.indices {
            left[index] += other.left[index] * gain
            right[index] += other.right[index] * gain
        }
    }

    /// Steps aside for the kick drum.
    mutating func duck(_ gains: [Double]) {
        for index in left.indices {
            left[index] *= gains[index]
            right[index] *= gains[index]
        }
    }

    func reverberated() -> Track {
        var result = self
        result.left = Self.room(left, 0)
        result.right = Self.room(right, 23)
        return result
    }

    /// Repeats that bounce between the sides.
    func echoed(_ delay: Double, _ feedback: Double) -> Track {
        var result = Track(left.count)
        let step = Int(delay * rate)
        for index in left.indices where index >= step {
            result.left[index] = (left[index - step] + right[index - step]) * 0.5 + result.right[index - step] * feedback
            result.right[index] = result.left[index - step] * feedback * 1.4
        }
        return result
    }

    private static func room(_ input: [Double], _ spread: Int) -> [Double] {
        var output = Array(repeating: 0.0, count: input.count)
        for length in [1214, 1293, 1390, 1476, 1548, 1623, 1695, 1760] {
            var line = Array(repeating: 0.0, count: length + spread), at = 0, damped = 0.0
            for index in input.indices {
                let value = line[at]
                damped = value * 0.72 + damped * 0.28
                line[at] = input[index] + damped * 0.8
                at = (at + 1) % line.count
                output[index] += value * 0.06
            }
        }
        for length in [605, 480, 371, 245] {
            var line = Array(repeating: 0.0, count: length + spread), at = 0
            for index in output.indices {
                let value = line[at]
                line[at] = output[index] + value * 0.5
                output[index] = value - output[index]
                at = (at + 1) % line.count
            }
        }
        return output
    }
}

// MARK: - The track

/// What the band does during a beat.
enum Part { case groove, build, drop, strip, silence }

@MainActor
struct Song {
    let score: Score
    let count: Int
    /// `room` and `echo` are what those effects hear.
    var drums: Track, bass: Track, chords: Track, lead: Track, effects: Track, room: Track, echo: Track
    var kicks: [Double] = []

    init(_ score: Score) {
        self.score = score
        count = Int(score.length * rate)
        drums = Track(count)
        (bass, chords, lead, effects, room, echo) = (drums, drums, drums, drums, drums, drums)
    }

    private func scene(_ name: String) -> Score.Scene { score.scenes.first { $0.name == name }! }

    private func part(_ beat: Double) -> Part {
        let ask = scene("approval"), vim = scene("terminal")
        // Half a beat of nothing makes a drop hit harder.
        if beat >= score.end || (ask.hit - 0.5 ..< ask.hit).contains(beat) || (vim.hit - 0.5 ..< vim.hit).contains(beat) { return .silence }
        if beat >= vim.hit { return .drop }
        if beat >= vim.start { return .strip }
        if beat >= ask.hit { return .drop }
        return beat >= ask.start ? .build : .groove
    }

    mutating func play() {
        let steps = Int(score.end * 4)
        for step in 0 ..< steps {
            let beat = Double(step) / 4
            // Every second sixteenth comes a little late, which is what makes it swing.
            let time = (beat + (step % 2 == 1 ? 0.035 : 0)) * score.beat
            strike(part(beat), step, time)
            play(part(beat), step, time)
        }
        for scene in score.scenes.dropFirst() { whoosh(scene.start * score.beat) }
        impact(0, 0.7)
        for scene in [scene("approval"), scene("terminal")] {
            rise(from: scene.hit - (scene.name == "approval" ? 8 : 4), to: scene.hit - 0.5)
            impact(scene.hit * score.beat, 1)
        }
        for (index, time) in score.pops.enumerated() {
            effects.add(Kit.pop, at: time, 0.34, pan: index % 2 == 0 ? -0.25 : 0.25)
            room.add(Kit.pop, at: time, 0.12)
        }
        finish()
    }

    private mutating func strike(_ part: Part, _ step: Int, _ time: Double) {
        let place = step % 16
        if part == .silence { return }
        if part == .groove || part == .drop {
            if place % 4 == 0 || (part == .drop && place == 14) { kick(time, 0.72) }
            if place % 8 == 4 { clap(time, 0.95) }
            if place % 4 == 2 { drums.add(Kit.openHat, at: time, 0.2, pan: 0.15) }
            drums.add(Kit.hat, at: time, place % 4 == 0 ? 0.08 : 0.13, pan: -0.2)
            if part == .drop, [3, 6, 11, 14].contains(place) { drums.add(Kit.cowbell, at: time, 0.24, pan: 0.35) }
        }
        if part == .build {
            if place % 2 == 0 { drums.add(Kit.tick, at: time, place % 4 == 0 ? 0.3 : 0.17, pan: place % 4 == 0 ? -0.3 : 0.3) }
            // The roll gets twice as fast, and then again.
            let left = scene("approval").hit - Double(step) / 4
            let every = left > 4 ? 4 : left > 2 ? 2 : 1
            if step % every == 0 { clap(time, 0.12 + 0.4 * pow(max(0, 1 - left / 8), 1.4)) }
        }
        if part == .strip {
            if place == 0 || place == 10 { kick(time, 0.68) }
            if place % 8 == 4 { drums.add(Kit.tick, at: time, 0.4) }
            if place % 2 == 0 { drums.add(Kit.hat, at: time, 0.09, pan: -0.2) }
        }
        if part != .build {
            // The pattern bongo players start with, and a few slaps.
            let high = [0, 2, 3, 6, 8, 10, 11, 14], low = [4, 7, 12, 13, 15]
            let accent = [0, 6, 11].contains(place) ? 0.62 : 0.4
            if high.contains(place) { drums.add([3, 11].contains(place) ? Kit.bongoSlap : Kit.bongoHigh, at: time, accent, pan: -0.45) }
            if low.contains(place) { drums.add(Kit.bongoLow, at: time, 0.5, pan: 0.45) }
        }
    }

    private mutating func play(_ part: Part, _ step: Int, _ time: Double) {
        let place = step % 16, bar = step / 16
        // Semitones above the chord's root. 99 is a rest.
        let groove = [0, 99, 0, 12, 99, 3, 99, 0, 99, 5, 99, 3, 0, 99, 10, 12]
        let driving = [0, 0, 12, 0, 0, 12, 0, 0, 12, 0, 0, 12, 0, 12, 7, 7]
        switch part {
        case .groove:
            if groove[place] < 99 { slap(28 + groove[place], time, 0.5) }
            let second = bar % 2 == 1
            if [3, 6, 11].contains(place) { stab(second ? [57, 61, 64, 67] : [55, 59, 62, 64], time, 0.36, 0.13) }
            if step >= Int(scene("windows").start * 4) {
                let riff = [76, 0, 0, 79, 0, 0, 81, 0, 79, 0, 76, 0, 74, 0, 0, 0]
                if riff[place] > 0 { pluck(riff[place], time, 0.42) }
            }
        case .drop:
            let last = score.end * 4 - Double(step) <= 16
            let (root, chord, tune) = harmony(bar, second: place >= 8, last: last)
            if driving[place] < 99 { slap(root + driving[place] % 12 + (driving[place] == 12 ? 12 : 0), time, 0.5) }
            if [0, 3, 6, 8, 11, 14].contains(place) { stab(chord, time, 0.42, place == 0 || place == 8 ? 0.26 : 0.15) }
            if tune[place] > 0 { pluck(tune[place], time, 0.55) }
        case .build:
            // A low note, repeated, that gets brighter.
            let open = 1 - (scene("approval").hit - Double(step) / 4) / 8
            if place % 2 == 0 { slap(28, time, 0.34 + 0.14 * open, brightness: 0.25 + open * 1.3) }
        case .strip:
            if groove[place] < 99 { slap(28 + groove[place], time, 0.42, brightness: 0.45) }
        case .silence:
            break
        }
    }

    /// C, D, E minor under a drop. The root is a bass note.
    private func harmony(_ bar: Int, second: Bool, last: Bool) -> (Int, [Int], [Int]) {
        let since = bar - Int(scene(Double(bar * 4) >= scene("terminal").hit ? "terminal" : "approval").hit) / 4
        let index = last ? (second ? 1 : 0) : since % 3
        return [
            (36, [60, 64, 67, 71], [76, 0, 79, 0, 81, 0, 79, 76, 0, 0, 74, 0, 76, 0, 79, 0]),
            (38, [62, 66, 69, 74], [74, 0, 78, 0, 81, 0, 78, 74, 0, 0, 76, 0, 78, 0, 81, 0]),
            (28, [59, 64, 67, 71], [83, 0, 83, 81, 0, 79, 0, 76, 0, 0, 74, 0, 76, 0, 0, 0]),
        ][index]
    }

    private mutating func kick(_ time: Double, _ gain: Double) {
        kicks.append(time)
        drums.add(Kit.kick, at: time, gain)
    }

    private mutating func clap(_ time: Double, _ gain: Double) {
        drums.add(Kit.clap, at: time, gain, pan: 0.05)
        room.add(Kit.clap, at: time, gain * 0.3)
    }

    /// A growling bass note.
    private mutating func slap(_ note: Int, _ time: Double, _ gain: Double, brightness: Double = 1) {
        var one = Saw(phase: 0.1), two = Saw(phase: 0.6), filter = Filter(.low), sub = 0.0
        let frequency = pitch(note)
        bass.add(sound(0.2) { t in
            sub += frequency / rate
            let raw = one.next(frequency * 2.006) * 0.5 + two.next(frequency * 1.994) * 0.5
            let growl = filter.next(raw, 260 + 4200 * brightness * exp(-t / 0.07), 1.6)
            let gate = min(1, t / 0.002) * min(1, max(0, (0.13 - t) / 0.03))
            return tanh(3 * growl + 0.75 * sin(2 * .pi * sub)) * gate
        }, at: time, gain)
    }

    /// A short bright chord of many saws.
    private mutating func stab(_ notes: [Int], _ time: Double, _ gain: Double, _ seconds: Double) {
        for (side, pan) in [(0, -0.6), (1, 0.6)] {
            var saws = notes.flatMap { note in
                [-0.12, -0.05, 0.04, 0.11].enumerated().map { index, cents in
                    (Saw(phase: Double((note * 7 + index * 31 + side * 53) % 97) / 97), pitch(note) * pow(2, (cents + Double(side) * 0.03) / 12))
                }
            }
            var filter = Filter(.low), high = Filter(.high)
            let chord = sound(seconds + 0.12) { t in
                var sum = 0.0
                for index in saws.indices { sum += saws[index].0.next(saws[index].1) }
                let shape = min(1, t / 0.003) * (t < seconds ? 1 : exp(-(t - seconds) / 0.03))
                return high.next(filter.next(sum / 6, 1400 + 8500 * exp(-t / 0.13), 0.9), 180) * shape
            }
            chords.add(chord, at: time, gain, pan: pan)
            room.add(chord, at: time, gain * 0.22, pan: pan)
        }
    }

    private mutating func pluck(_ note: Int, _ time: Double, _ gain: Double) {
        var one = Saw(phase: 0.2), two = Saw(phase: 0.7), filter = Filter(.low)
        let frequency = pitch(note)
        let string = sound(0.3) { t in
            let raw = one.next(frequency * 1.003) + two.next(frequency * 0.997) + 0.6 * sin(.pi * frequency * t)
            return filter.next(raw, 700 + 5200 * exp(-t / 0.06), 1.4) * exp(-t / 0.1) * min(1, t / 0.0015) * 0.6
        }
        lead.add(string, at: time, gain)
        echo.add(string, at: time, gain * 0.42)
        room.add(string, at: time, gain * 0.18)
    }

    /// Air that rushes in until a scene changes.
    private mutating func whoosh(_ time: Double) {
        var band = Filter(.band)
        let ahead = 0.42
        effects.add(sound(ahead + 0.22) { t in
            let swell = t < ahead ? pow(t / ahead, 2.2) : exp(-(t - ahead) / 0.05)
            return band.next(noise.next(), 500 + 5200 * min(1, t / ahead), 1.1) * swell
        }, at: time - ahead, 0.34)
        effects.add(Kit.crash, at: time, 0.16, pan: 0.2)
    }

    private mutating func rise(from start: Double, to end: Double) {
        let seconds = (end - start) * score.beat
        var band = Filter(.band), one = Saw(phase: 0), two = Saw(phase: 0.4), low = Filter(.low)
        let air = sound(seconds) { t in
            let x = t / seconds, fade = min(1, (seconds - t) / 0.01)
            let siren = one.next(164.8 * pow(4, x * x)) + two.next(165.9 * pow(4, x * x))
            return (band.next(noise.next(), 400 * pow(22, x), 1.5) * 0.9 + low.next(siren, 500 + 5000 * x) * 0.22) * pow(x, 1.7) * fade
        }
        effects.add(air, at: start * score.beat, 0.4)
        room.add(air, at: start * score.beat, 0.1)
    }

    private mutating func impact(_ time: Double, _ gain: Double) {
        effects.add(Kit.boom, at: time, 0.42 * gain)
        effects.add(Kit.crash, at: time, 0.34 * gain, pan: -0.15)
        room.add(Kit.clap, at: time, 0.35 * gain)
    }

    /// One last chord, and the bongos get the last word.
    private mutating func finish() {
        let time = score.end * score.beat
        kick(time, 0.8)
        clap(time, 0.7)
        impact(time, 1)
        stab([52, 59, 64, 68, 71, 76], time, 0.5, 0.5)
        slap(28, time, 0.6)
        for (offset, low) in [(0.75, false), (1.0, false), (1.5, true)] where time + offset * score.beat < score.length - 0.15 {
            drums.add(low ? Kit.bongoLow : Kit.bongoHigh, at: time + offset * score.beat, 0.5, pan: low ? 0.3 : -0.3)
            room.add(low ? Kit.bongoLow : Kit.bongoHigh, at: time + offset * score.beat, 0.25)
        }
    }

    func mixed() -> Track {
        var gains = Array(repeating: 1.0, count: count)
        for kick in kicks {
            let start = Int(kick * rate)
            for index in start ..< min(count, start + Int(0.3 * rate)) {
                gains[index] = min(gains[index], 1 - 0.72 * exp(-Double(index - start) / rate / 0.085))
            }
        }
        var music = bass
        music.add(chords)
        music.add(lead)
        music.add(echo.echoed(score.beat * 0.75, 0.35))
        music.duck(gains)
        music.add(drums)
        music.add(effects)
        music.add(room.reverberated())
        var highs = (Filter(.high), Filter(.high))
        let fade = 0.3 * rate
        for index in 0 ..< count {
            let out = min(1, Double(count - index) / fade) * 0.62
            music.left[index] = tanh(highs.0.next(music.left[index], 30) * out) * 0.7
            music.right[index] = tanh(highs.1.next(music.right[index], 30) * out) * 0.7
        }
        return music
    }
}

/// Writes 16-bit PCM.
func write(_ track: Track, to path: String) throws {
    var data = Data()
    func add<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
    let bytes = track.left.count * 4
    data.append(contentsOf: "RIFF".utf8)
    add(UInt32(36 + bytes))
    data.append(contentsOf: "WAVEfmt ".utf8)
    add(UInt32(16))
    add(UInt16(1))
    add(UInt16(2))
    add(UInt32(rate))
    add(UInt32(rate) * 4)
    add(UInt16(4))
    add(UInt16(16))
    data.append(contentsOf: "data".utf8)
    add(UInt32(bytes))
    for index in track.left.indices {
        for sample in [track.left[index], track.right[index]] { add(Int16(max(-1, min(1, sample)) * 32767)) }
    }
    try data.write(to: URL(fileURLWithPath: path))
}

@main
struct RenderStoreMusic {
    @MainActor
    static func main() throws {
        let score = try JSONDecoder().decode(Score.self, from: Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1])))
        var song = Song(score)
        song.play()
        try write(song.mixed(), to: score.output)
    }
}
