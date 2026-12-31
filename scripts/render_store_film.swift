// Draws what a store video adds to its recording, for scripts/generate_store_demo_videos.py, with
// the pieces of render_store_screenshots.swift. It writes two lines, then raw BGRA frames:
//
//   SCREEN <x> <y> <width> <height>    where the recording goes under the frames
//   POPS <seconds>...                  when a note shows up, for the music
//
// Colors are not multiplied by alpha, because ffmpeg darkens RGB when it blends those that are.
//
// Nothing dissolves. A scene ends when the ground of the next one grows out of the monkey's corner
// and covers the old words, and only then do the new words come in, so two headlines never mix.
import Accelerate
import AppKit
import SwiftUI

struct Film: Decodable {
    struct Scene: Decodable {
        /// A moment that has notes. `raw` is what the app showed, without its extension.
        struct Beat: Decodable {
            let name: String
            let start: CGFloat, end: CGFloat
            let raw: String
        }

        let copy: Copy
        let start: CGFloat, end: CGFloat
        let beats: [Beat]

        private enum Key: CodingKey { case start, end, beats }

        init(from decoder: Decoder) throws {
            copy = try Copy(from: decoder)
            let values = try decoder.container(keyedBy: Key.self)
            start = try values.decode(CGFloat.self, forKey: .start)
            end = try values.decode(CGFloat.self, forKey: .end)
            beats = try values.decode([Beat].self, forKey: .beats)
        }
    }

    /// A last page without the app, for videos that run where nobody knows its name.
    struct SignOff: Decodable {
        let copy: Copy
        let start: CGFloat

        private enum Key: CodingKey { case start }

        init(from decoder: Decoder) throws {
            copy = try Copy(from: decoder)
            start = try decoder.container(keyedBy: Key.self).decode(CGFloat.self, forKey: .start)
        }
    }

    /// full_screen, or a device of a store screenshot. promo is a wide page.
    let layout: String
    let size: [CGFloat]
    let video: [CGFloat]
    let fps: CGFloat
    let frames: Int
    /// Seconds between two beats of the music.
    let beat: CGFloat
    let scenes: [Scene]
    let signOff: SignOff?
}

// MARK: - Motion

/// Everything that differs between two frames.
struct Shot: Equatable {
    var scene = 0
    /// How far each line of the words has come in.
    var words: [CGFloat] = []
    /// On a full-screen video, how far the ground has shrunk to the card.
    var card: CGFloat = 1
    /// How far the monkey is up.
    var monkey: CGFloat = 0
    var eyes: [String] = []
    var beat: Int?
    var notes: [CGFloat] = []
    /// How far the ground of the next scene has grown.
    var wipe: CGFloat = 0
    /// How far the sign-off has come in, once it covers everything.
    var signOff: [CGFloat] = []
}

private enum Timing {
    /// The end of a scene, in seconds before the cut.
    static let notesOut: CGFloat = 0.5, monkeyOut: CGFloat = 0.46, wipe: CGFloat = 0.3
    static let noteIn: CGFloat = 0.5, noteOut: CGFloat = 0.12
    /// A full-screen video opens on the headline alone.
    static let title: CGFloat = 0.6
}

@MainActor
struct Projector {
    private let film: Film
    private let canvas: CGSize
    private let format: Format
    private let place: Placement
    /// By scene and beat.
    private var remarks: [[[Remark]]] = []

    private var fullScreen: Bool { film.layout == "full_screen" }

    init(_ film: Film) throws {
        self.film = film
        canvas = CGSize(width: film.size[0], height: film.size[1])
        let video = CGSize(width: film.video[0], height: film.video[1])
        format = Format(device: film.layout, canvas: canvas, capture: video, video: true)
        place = format.placement(video)
        for scene in film.scenes {
            remarks.append(try scene.beats.map {
                try Composer(device: film.layout, capture: Capture($0.raw), format: format, place: place)
                    .remarks(scene.copy.scene, $0.name)
            })
        }
    }

    func run() throws {
        let screen = place(CGRect(origin: .zero, size: CGSize(width: film.video[0], height: film.video[1])))
        let pops = zip(film.scenes, remarks).flatMap { scene, notes in
            zip(scene.beats, notes).flatMap { beat, notes in notes.indices.map { start(of: $0, in: beat) } }
        }
        print("SCREEN \(screen.minX) \(screen.minY) \(screen.width) \(screen.height)")
        print("POPS \(pops.map { String(format: "%.3f", $0) }.joined(separator: " "))")
        fflush(stdout)
        var last: (Shot, Data)?
        for frame in 0 ..< film.frames {
            let shot = try shot(at: CGFloat(frame) / film.fps)
            if last?.0 != shot {
                last = try autoreleasepool {
                    let bitmap = try draw(view(shot), canvas, CGImageAlphaInfo.premultipliedFirst.rawValue
                        | CGBitmapInfo.byteOrder32Little.rawValue)
                    var pixels = vImage_Buffer(data: bitmap.data, height: vImagePixelCount(bitmap.height),
                                               width: vImagePixelCount(bitmap.width), rowBytes: bitmap.bytesPerRow)
                    // Alpha comes last in BGRA as well.
                    vImageUnpremultiplyData_RGBA8888(&pixels, &pixels, vImage_Flags(kvImageNoFlags))
                    return (shot, Data(bytes: bitmap.data!, count: bitmap.bytesPerRow * bitmap.height))
                }
            }
            try FileHandle.standardOutput.write(contentsOf: last!.1)
        }
    }

    /// Notes of one beat follow each other in time with the music.
    private func start(of note: Int, in beat: Film.Scene.Beat) -> CGFloat {
        beat.start + CGFloat(note) * film.beat
    }

    private func shot(at time: CGFloat) throws -> Shot {
        var shot = Shot()
        shot.scene = film.scenes.lastIndex { $0.start <= time } ?? 0
        let scene = film.scenes[shot.scene], since = time - scene.start, left = scene.end - time
        if let signOff = film.signOff, time >= signOff.start {
            shot.signOff = (0 ..< 4).map { ramp(time - signOff.start, 0.12 * CGFloat($0), 0.12 * CGFloat($0) + 0.4) }
            shot.eyes = blinks(time - signOff.start) ? ["-", "-"] : signOff.copy.eyes
            return shot
        }
        let opens = shot.scene == 0
        let hold = fullScreen && opens ? Timing.title : 0
        let lines = scene.copy.headline.components(separatedBy: "\n").count + 1
        // The first frame has to say something: some places show it as a still.
        shot.words = (0 ..< lines).map { opens ? 1 : ramp(since, 0.04 + 0.09 * CGFloat($0), 0.4 + 0.09 * CGFloat($0)) }
        if fullScreen { shot.card = 1 - pow(1 - ramp(since, hold, hold + 0.42), 3) }
        let up = hold + (fullScreen ? 0.36 : 0.14)
        // Without a page to follow, everything stays until the last frame.
        let stays = shot.scene == film.scenes.count - 1 && film.signOff == nil
        shot.monkey = left < Timing.monkeyOut && !stays
            ? 1 - ramp(Timing.monkeyOut - left, 0, 0.18) : overshoot(ramp(since, up, up + 0.36))
        shot.beat = scene.beats.lastIndex { $0.start <= time }
        if let index = shot.beat {
            let beat = scene.beats[index], end = stays ? scene.end + 1 : min(beat.end, scene.end - Timing.notesOut)
            shot.notes = remarks[shot.scene][index].indices.map { note in
                time < end ? ramp(time - start(of: note, in: beat), 0, Timing.noteIn)
                    : 1 + ramp(time - end, 0, Timing.noteOut)
            }
            shot.eyes = Self.eyes[scene.copy.scene + "/" + beat.name] ?? scene.copy.eyes
        } else {
            shot.eyes = scene.copy.eyes
        }
        if blinks(since) { shot.eyes = ["-", "-"] }
        if !stays { shot.wipe = ramp(Timing.wipe - left, 0, Timing.wipe) }
        return shot
    }

    /// How the monkey takes it.
    private static let eyes = ["approval/shipped": ["^", "^"], "terminal/free": ["^", "^"]]

    private func blinks(_ time: CGFloat) -> Bool {
        (time - 1.7).truncatingRemainder(dividingBy: 2.1) > 0 && (time - 1.7).truncatingRemainder(dividingBy: 2.1) < 0.12
    }

    // MARK: Views

    private func view(_ shot: Shot) throws -> AnyView {
        if let signOff = film.signOff, !shot.signOff.isEmpty {
            return AnyView(ZStack(alignment: .topLeading) {
                Backdrop(look: Look.named[signOff.copy.ground]!, canvas: canvas, flipped: false)
                SignOffPage(copy: signOff.copy, canvas: canvas, eyes: shot.eyes, shown: shot.signOff)
            })
        }
        let scene = film.scenes[shot.scene], look = try scene.copy.look()
        let last = shot.scene == film.scenes.count - 1
        let next = last ? film.signOff?.copy : film.scenes[shot.scene + 1].copy
        let ground = shot.wipe > 0 ? try next.map { copy in
            try Wipe(look: copy.look(), canvas: canvas, flipped: flipped(copy), center: corner(scene.copy), size: shot.wipe)
        } : nil
        let notes = ZStack(alignment: .topLeading) {
            if let beat = shot.beat {
                ForEach(Array(remarks[shot.scene][beat].enumerated()), id: \.offset) { index, remark in
                    if shot.notes[index] > 0, shot.notes[index] < 2 { staged(remark, shot.notes[index]) }
                }
            }
        }
        if fullScreen {
            let card = card(scene.copy)
            return AnyView(ZStack(alignment: .topLeading) {
                Color.clear
                CardView(copy: scene.copy, look: look, canvas: canvas, card: card, format: format, settled: shot.card,
                         monkey: shot.monkey, eyes: shot.eyes, shown: shot.words, flipped: flipped(scene.copy),
                         opens: shot.scene == 0)
                notes
                ground
            })
        }
        return AnyView(ZStack(alignment: .topLeading) {
            Backdrop(look: look, canvas: canvas, flipped: flipped(scene.copy))
            // It ducks behind the device, but is wider than the corner it looks over.
            Monkey(eyes: shot.eyes, look: look, size: format.monkey)
                .position(x: format.monkeyAt.x, y: format.monkeyAt.y - format.monkey * (0.19 - (1 - shot.monkey) * 0.8))
                .mask(Rectangle().frame(height: canvas.height).offset(y: format.monkeyAt.y + format.monkey * 0.128 - canvas.height))
            Heading(copy: scene.copy, look: look, format: format, shown: shot.words)
            // The sign-off covers the device too.
            if !last { ground }
            Device(image: nil, screen: CGSize(width: film.video[0], height: film.video[1]), place: place,
                   kind: film.layout, corner: format.corner)
            notes
            if last { ground }
        })
    }

    private func staged(_ remark: Remark, _ stage: CGFloat) -> Remark {
        var remark = remark
        remark.stage = stage
        return remark
    }

    private func flipped(_ copy: Copy) -> Bool { copy.scene.count % 2 == 0 }

    private func corner(_ copy: Copy) -> CGPoint {
        guard fullScreen else { return format.monkeyAt }
        let card = card(copy)
        return CGPoint(x: card.maxX - format.monkey * 0.62, y: card.minY)
    }

    /// Where the words go on a full-screen video: clear of what the scene is about.
    private func card(_ copy: Copy) -> CGRect {
        // A tablet lists the windows on the left.
        let tablet = canvas.width > canvas.height * 0.6
        let width = format.text.width * (tablet ? 0.89 : 1), inset = format.detail * 1.3
        let words = NSHostingView(rootView: Words(copy: copy, look: Look.named["teal"]!, headline: format.headline,
                                                  detail: format.detail, width: width - inset * 2, detailWidth: width - inset * 2))
        let height = words.fittingSize.height + inset * 1.8
        let bottom: CGFloat = tablet ? ["approval": 0.72][copy.scene] ?? 0.95
            : ["windows": 0.4, "approval": 0.655][copy.scene] ?? 0.968
        let middle = canvas.width * (tablet && !["preview", "terminal"].contains(copy.scene) ? 0.655 : 0.5)
        return CGRect(x: middle - width / 2, y: canvas.height * bottom - height, width: width, height: height)
    }
}

/// The ground of the next scene, growing out of a point until it covers everything.
struct Wipe: View {
    let look: Look
    let canvas: CGSize
    let flipped: Bool
    let center: CGPoint
    let size: CGFloat

    var body: some View {
        let reach = hypot(max(center.x, canvas.width - center.x), max(center.y, canvas.height - center.y)) * 1.02
        let radius = reach * pow(size, 1.6)
        Backdrop(look: look, canvas: canvas, flipped: flipped)
            .mask(Circle().frame(width: radius * 2, height: radius * 2).position(center))
    }
}

/// The words of a full-screen video. They start out covering the app and shrink to a card, with the
/// monkey looking over it.
struct CardView: View {
    let copy: Copy
    let look: Look
    let canvas: CGSize
    let card: CGRect
    let format: Format
    let settled: CGFloat
    let monkey: CGFloat
    let eyes: [String]
    let shown: [CGFloat]
    let flipped: Bool
    /// Whether this is the first page, which starts with the words and the monkey alone.
    let opens: Bool

    private func between(_ from: CGFloat, _ to: CGFloat) -> CGFloat { from + (to - from) * settled }

    var body: some View {
        // The corners of the color start outside the picture.
        let edge = canvas.width * 0.12
        let rect = CGRect(x: between(-edge, card.minX), y: between(-edge, card.minY),
                          width: between(canvas.width + edge * 2, card.width),
                          height: between(canvas.height + edge * 2, card.height))
        let shape = RoundedRectangle(cornerRadius: format.detail * 1.1, style: .continuous)
        let inset = format.detail * 1.3
        // Green fur stands out from the dark app.
        Monkey(eyes: eyes, look: Look.named["night"]!, size: format.monkey)
            .position(x: card.maxX - format.monkey * 0.62, y: card.minY - format.monkey * (0.19 - (1 - monkey) * 0.8))
            .opacity(monkey > 0 && settled == 1 ? 1 : 0)
        ZStack(alignment: .topLeading) {
            Backdrop(look: look, canvas: canvas, flipped: flipped)
            if opens, settled < 1 {
                let size = min(canvas.width, canvas.height * 0.6) * 0.7
                Monkey(eyes: copy.eyes, look: look, size: size)
                    .position(x: canvas.width / 2, y: canvas.height - size * (0.19 - settled * 1.6))
            }
        }
        .mask(shape.frame(width: rect.width, height: rect.height).position(x: rect.midX, y: rect.midY))
        shape.strokeBorder(Color.green, lineWidth: format.line).frame(width: rect.width, height: rect.height)
            .position(x: rect.midX, y: rect.midY)
        Words(copy: copy, look: look, headline: format.headline, detail: format.detail, width: card.width - inset * 2,
              detailWidth: card.width - inset * 2, shown: shown)
            .frame(width: card.width - inset * 2, alignment: .leading)
            .scaleEffect(between(min(1.3, canvas.width * 0.88 / (card.width - inset * 2)), 1))
            .position(x: between(canvas.width / 2, card.midX), y: between(canvas.height * 0.45, card.midY))
    }
}

struct SignOffPage: View {
    let copy: Copy
    let canvas: CGSize
    let eyes: [String]
    let shown: [CGFloat]

    var body: some View {
        let look = Look.named[copy.ground]!, unit = min(canvas.width, canvas.height * 1.15)
        VStack(spacing: unit * 0.02) {
            Monkey(eyes: eyes, look: look, size: unit * 0.42).scaleEffect(max(0.001, overshoot(shown[0])))
            Text(copy.headline).font(Font(Typeface.inter.font(unit * 0.135, weight: 850) as CTFont))
                .tracking(-unit * 0.0047).foregroundStyle(look.headline).fixedSize().scaleEffect(max(0.001, overshoot(shown[1])))
            Text(copy.detail).font(Font(Typeface.inter.font(unit * 0.047, weight: 560) as CTFont))
                .foregroundStyle(look.detail).fixedSize().opacity(shown[2])
        }
        .position(x: canvas.width / 2, y: canvas.height * 0.47)
    }
}

// MARK: - Notes

extension Composer {
    /// The notes of a moment in a video, which has the whole screen to show and maybe a card to avoid.
    func remarks(_ scene: String, _ beat: String) throws -> [Remark] {
        switch "\(scene)/\(beat)" {
        case "chat/asked":
            let prompt = place(try capture.text("Six bananas"))
            return [remark("You, in bed", at: CGPoint(x: prompt.maxX - note * 4, y: prompt.minY - note * 3.4),
                           to: CGPoint(x: prompt.midX, y: prompt.minY - note * 0.3), bend: 0.6)]
        case "chat/fixed":
            let usage = try capture.text("context", last: true)
            let result = place(capture.text(above: usage) ?? usage)
            return [remark("Found it. Fixed it. Tested it.", at: CGPoint(x: result.minX + note * 6, y: result.maxY + note * 3.3),
                           to: CGPoint(x: result.minX + note * 3, y: result.maxY + note * 0.1), bend: 0.6)]
        case "handoff/passed":
            let codex = place(try capture.text("Codex ·")), usage = try capture.text("context", last: true)
            let result = place(capture.text(above: usage) ?? usage)
            return [
                // Clear of the prompt, which is a single line right above on a tablet.
                remark("Did the actual work", at: CGPoint(x: screen.maxX - note * 5.4, y: codex.midY + note * (hasSidebar ? 2.6 : -2.3)),
                       to: CGPoint(x: codex.minX + codex.height * 7.8, y: codex.midY), bend: hasSidebar ? 1 : -1),
                remark("Wrote the status update", at: CGPoint(x: result.minX + note * 6, y: result.maxY + note * 3.3),
                       to: CGPoint(x: result.minX + note * 3, y: result.maxY + note * 0.1), bend: 0.6),
            ]
        case "windows/list":
            let waiting = place(try capture.text("waiting"))
            guard let idle = capture.all("idle").map({ place($0) }).last(where: { $0.maxY < screen.maxY - note * 3 }) else {
                throw Problem("No agent on the windows page is idle")
            }
            if hasSidebar {
                return [
                    remark("Needs an adult", at: CGPoint(x: waiting.maxX + note * 9, y: waiting.midY + note * 9),
                           to: CGPoint(x: waiting.maxX + note * 0.6, y: waiting.midY), bend: 2),
                    remark("Slacking", at: CGPoint(x: idle.maxX + note * 8, y: idle.midY + note * 4),
                           to: CGPoint(x: idle.maxX + note * 0.6, y: idle.midY), bend: 1),
                ]
            }
            return [
                remark("Needs an adult", at: CGPoint(x: waiting.minX - note * 5, y: waiting.minY - note * 5.4),
                       to: CGPoint(x: waiting.midX, y: waiting.minY - note * 0.2), bend: -1),
                remark("Slacking", at: CGPoint(x: canvas.maxX - note * 2.4, y: idle.maxY + note * 2.4),
                       to: CGPoint(x: idle.midX, y: idle.maxY + note * 0.2), bend: 0.8),
            ]
        case "approval/asked":
            // The agent picks the title of the request, which can be the command itself.
            let yes = place(try capture.text("Yes", last: true)), command = place(try capture.text("npm run deploy", last: true))
            guard command.midY > canvas.midY else { throw Problem("The agent asks for something else than the deploy") }
            // Beside a list of windows, the request is at the bottom of the screen. The list is not that long, so the
            // note goes there and leaves the command alone.
            let word = hasSidebar
                ? remark("You have\nthe last word", at: CGPoint(x: yes.minX - note * 7.2, y: yes.midY - note * 1.4),
                         to: CGPoint(x: yes.minX - note * 0.8, y: yes.midY), bend: -0.6)
                : remark("You have the last word", at: CGPoint(x: yes.midX + note * 6, y: yes.maxY + note * 3.6),
                         to: CGPoint(x: yes.midX, y: yes.maxY + note * 0.35), bend: 1)
            let end = command.minX + min(command.width, command.height * 8)
            return [
                remark("Exactly this", at: CGPoint(x: end + note * 6, y: command.midY - note * 1.2),
                       to: CGPoint(x: end + note * 0.5, y: command.midY), bend: 0.5),
                word,
            ]
        case "approval/shipped":
            let prompt = try capture.text("Ship the bunch")
            // The use of the context stands at the left edge of the chat.
            let edge = try capture.text("context", last: true).minX - prompt.height
            guard let deploy = capture.text(below: prompt, from: edge).map({ place($0) }) else { throw Problem("The chat shows no deploy") }
            // The deploy folds up when it is done, so only its first line stays put.
            return [remark("Bold move", at: CGPoint(x: deploy.minX + note * 10, y: deploy.maxY + note * 4),
                           to: CGPoint(x: deploy.minX + deploy.height * 3, y: deploy.maxY + note * 0.1), bend: 0.8)]
        case "terminal/stuck":
            let escape = place(try capture.text("Esc"))
            return [remark("Look what we found", at: CGPoint(x: escape.midX + note * 7, y: escape.midY - note * 5.6),
                           to: CGPoint(x: escape.midX, y: escape.minY - note * 0.2), bend: 1)]
        case "terminal/free":
            guard let cursor = capture.widget(named: "terminal-cursor").map({ place($0) }) else {
                throw Problem("The terminal shows no cursor")
            }
            return [remark("No reboot required", at: CGPoint(x: cursor.maxX + note * 7, y: cursor.midY + note * 4),
                           to: CGPoint(x: cursor.maxX + note * 0.5, y: cursor.midY), bend: 1)]
        case "preview/fixed":
            // A web page has no marks, but only the discount is this green.
            guard let discount = capture.area(red: 0x1F, green: 0x7A, blue: 0x4D).map({ place($0) }) else {
                throw Problem("The shop on the preview page shows no discount")
            }
            // Keep the note between the label and the amount, clear of the total below.
            return [remark("Fixed it.", at: CGPoint(x: discount.minX - note * 4.5, y: discount.midY),
                           to: CGPoint(x: discount.minX - note * 0.5, y: discount.midY))]
        default:
            throw Problem("No notes are designed for \(beat) of the scene \(scene)")
        }
    }
}
