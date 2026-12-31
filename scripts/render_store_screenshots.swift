// Frames and annotates the raw captures of scripts/generate_store_screenshots.py, which compiles
// and calls this. The store videos are drawn with the same pieces; see render_store_film.swift.
//
// Usage: render_store_screenshots <jobs.json>
//
// The look comes from the app icon: a dark monkey whose eyes are a green prompt, on teal. A page is
// a headline with some cheek, a plain line of detail, a device that runs off the bottom edge with the
// monkey looking over it, and notes that point at parts of the real app. Notes find those parts by the
// text and widget positions saved with each capture, so they follow the app when its layout moves.
import AppKit
import SwiftUI

// MARK: - Palette and type

extension Color {
    init(hex: UInt32) {
        self.init(.sRGB, red: Double(hex >> 16 & 0xFF) / 255, green: Double(hex >> 8 & 0xFF) / 255,
                  blue: Double(hex & 0xFF) / 255)
    }

    static let ink = Color(hex: 0x121417)
    static let green = Color(hex: 0x7CFF8A)
    static let teal = Color(hex: 0x14756C)
    static let night = Color(hex: 0x0B2B2A)
    static let mist = Color(hex: 0xE6FBE9)
}

/// The app's own typefaces, which are variable fonts.
enum Typeface: String {
    case inter = "Inter"
    case mono = "JetBrainsMono"

    @MainActor private static var loaded: [Typeface: CTFontDescriptor] = [:]

    @MainActor static func load(_ folder: URL) throws {
        for face in [Typeface.inter, .mono] {
            let url = folder.appendingPathComponent("\(face.rawValue).ttf")
            guard let found = (CTFontManagerCreateFontDescriptorsFromURL(url as CFURL) as? [CTFontDescriptor])?.first else {
                throw Problem("\(url.path) is not a font")
            }
            loaded[face] = found
        }
    }

    @MainActor func font(_ size: CGFloat, weight: Int) -> NSFont {
        var axes: [NSNumber: NSNumber] = [0x7767_6874: NSNumber(value: weight)] // wght
        if self == .inter { axes[0x6F70_737A] = 32 } // opsz
        let descriptor = CTFontDescriptorCreateCopyWithAttributes(
            Self.loaded[self]!, [kCTFontVariationAttribute: axes] as CFDictionary)
        return CTFontCreateWithFontDescriptor(descriptor, size, nil) as NSFont
    }
}

/// The ground a page stands on and the colors that read on it.
struct Look {
    let ground: Color
    let shape: Color
    let headline: Color
    let detail: Color
    /// The monkey's fur and eyes.
    var fur = Color.ink
    var eyes = Color.green

    static let named: [String: Look] = [
        "teal": Look(ground: .teal, shape: Color(hex: 0x1B8479), headline: .white, detail: .mist),
        "green": Look(ground: .green, shape: Color(hex: 0x9BFFA6), headline: .ink, detail: Color(hex: 0x17403A)),
        "night": Look(ground: .night, shape: Color(hex: 0x11403D), headline: .green, detail: .mist,
                      fur: .green, eyes: .ink),
    ]
}

// MARK: - Jobs and captures

struct Problem: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

/// What a page or a scene of a video says; see store/scenes.json.
struct Copy: Decodable {
    let scene: String
    let headline: String
    let detail: String
    /// What the monkey's two eyes show, one character each.
    let eyes: [String]
    let ground: String
    let pro: Bool

    func look() throws -> Look {
        guard let look = Look.named[ground] else { throw Problem("The \(scene) page needs a known ground") }
        return look
    }
}

struct Jobs: Decodable {
    struct Page: Decodable {
        let copy: Copy
        /// phone, ipad, duo, android_phone, android_tablet or mac: a store screenshot. feature: Google
        /// Play's wide banner.
        let device: String
        /// A capture without its extension.
        let raw: String
        let output: String
        let size: [CGFloat]

        private enum Key: CodingKey { case device, raw, output, size }

        init(from decoder: Decoder) throws {
            copy = try Copy(from: decoder)
            let values = try decoder.container(keyedBy: Key.self)
            device = try values.decode(String.self, forKey: .device)
            raw = try values.decode(String.self, forKey: .raw)
            output = try values.decode(String.self, forKey: .output)
            size = try values.decode([CGFloat].self, forKey: .size)
        }
    }

    let fonts: String
    let pages: [Page]?
    let film: Film?
}

struct Capture {
    let image: NSImage
    /// Pixel size of the capture.
    let size: CGSize
    private let texts: [(String, CGRect)]
    private let keys: [(String, CGRect)]
    private let name: String

    /// `path` has no extension: the picture is a PNG and the marks are JSON.
    init(_ path: String) throws {
        struct Marks: Decodable {
            struct Mark: Decodable {
                let label: String, rect: CGRect
                init(from decoder: Decoder) throws {
                    var list = try decoder.unkeyedContainer()
                    label = try list.decode(String.self)
                    let numbers = try (0 ..< 4).map { _ in try list.decode(CGFloat.self) }
                    rect = CGRect(x: numbers[0], y: numbers[1], width: numbers[2], height: numbers[3])
                }
            }
            let width: CGFloat
            let texts: [Mark], keys: [Mark]
        }
        name = (path as NSString).lastPathComponent
        guard let data = FileManager.default.contents(atPath: path + ".png"), let bitmap = NSBitmapImageRep(data: data) else {
            throw Problem("\(path).png is not a picture")
        }
        size = CGSize(width: bitmap.pixelsWide, height: bitmap.pixelsHigh)
        bitmap.size = size
        let image = NSImage(size: size)
        image.addRepresentation(bitmap)
        self.image = image
        let marks = try JSONDecoder().decode(Marks.self, from: Data(contentsOf: URL(fileURLWithPath: path + ".json")))
        let scale = size.width / marks.width
        func pixels(_ mark: Marks.Mark) -> (String, CGRect) {
            (mark.label, mark.rect.applying(CGAffineTransform(scaleX: scale, y: scale)))
        }
        texts = marks.texts.map(pixels)
        keys = marks.keys.map(pixels)
    }

    /// Where the app shows text that contains `label`.
    func text(_ label: String, last: Bool = false) throws -> CGRect {
        guard let rect = find(label, last: last) else {
            throw Problem("\(name) does not show \"\(label)\". It shows: \(texts.map(\.0).joined(separator: " | "))")
        }
        return rect
    }

    func find(_ label: String, last: Bool = false) -> CGRect? {
        (last ? texts.last { $0.0.contains(label) } : texts.first { $0.0.contains(label) })?.1
    }

    /// The last text in an area that contains `label`.
    func last(in area: CGRect, where label: String) -> CGRect? {
        texts.last { $0.0.contains(label) && area.contains($0.1) }?.1
    }

    func all(_ label: String) -> [CGRect] { texts.filter { $0.0 == label }.map(\.1) }

    /// Where the first row of text below an area starts, not counting text further left than `edge`.
    func text(below area: CGRect, from edge: CGFloat) -> CGRect? {
        let below = texts.map(\.1).filter { $0.minY >= area.maxY && $0.minX >= edge }
        guard let first = below.min(by: { $0.minY < $1.minY }) else { return nil }
        return below.filter { $0.minY < first.maxY }.min { $0.minX < $1.minX }
    }

    /// The first line in an area, whatever the agent wrote there. Icons are text as well, but no wider than high.
    func title(in area: CGRect) -> CGRect? {
        texts.map(\.1).filter { area.contains($0) && $0.width > $0.height * 1.5 }.min { $0.minY < $1.minY }
    }

    /// The closest text that stands above an area.
    func text(above area: CGRect) -> CGRect? {
        texts.map(\.1).filter { $0.maxY <= area.minY + 2 && $0.minX < area.maxX && $0.maxX > area.minX }
            .max { $0.maxY < $1.maxY }
    }

    /// The part of the right half that has a color, without specks of it elsewhere.
    func area(red: Int, green: Int, blue: Int) -> CGRect? {
        guard let bitmap = image.representations.first as? NSBitmapImageRep, let data = bitmap.bitmapData else { return nil }
        let rows = (0 ..< bitmap.pixelsHigh).map { y in
            (bitmap.pixelsWide / 2 ..< bitmap.pixelsWide).filter { x in
                let pixel = data + y * bitmap.bytesPerRow + x * bitmap.bitsPerPixel / 8
                return abs(Int(pixel[0]) - red) < 6 && abs(Int(pixel[1]) - green) < 6 && abs(Int(pixel[2]) - blue) < 6
            }
        }
        guard let densest = rows.indices.max(by: { rows[$0].count < rows[$1].count }), !rows[densest].isEmpty else { return nil }
        var top = densest, bottom = densest
        while top > 0, !rows[top - 1].isEmpty { top -= 1 }
        while bottom < rows.count - 1, !rows[bottom + 1].isEmpty { bottom += 1 }
        let columns = rows[top ... bottom].joined()
        let left = columns.min()!, right = columns.max()!
        return CGRect(x: left, y: top, width: right - left + 1, height: bottom - top + 1)
    }

    func color(at point: CGPoint) -> Color {
        let bitmap = image.representations.first as? NSBitmapImageRep
        guard let color = bitmap?.colorAt(x: Int(point.x), y: Int(point.y)) else { return .black }
        // The numbers are the picture's, in sRGB, but the color claims another space.
        return Color(.sRGB, red: color.redComponent, green: color.greenComponent, blue: color.blueComponent)
    }

    func widget(named key: String) -> CGRect? { keys.last { $0.0 == key }?.1 }

    /// The smallest keyed widget around a point.
    func widget(around rect: CGRect, prefix: String = "") -> CGRect? {
        keys.filter { $0.0.hasPrefix(prefix) && $0.1.contains(CGPoint(x: rect.midX, y: rect.midY)) }
            .min { $0.1.width * $0.1.height < $1.1.width * $1.1.height }?.1
    }
}

// MARK: - Layout

/// Where things go on one kind of page, in pixels.
struct Format {
    let canvas: CGSize
    /// The column the headline is set in.
    let text: CGRect
    let headline: CGFloat
    let detail: CGFloat
    /// Text size of a note. Lines, corners and shadows follow it.
    let note: CGFloat
    /// Center of the device's top edge, and the width of its screen.
    let deviceTop: CGPoint
    let screenWidth: CGFloat
    /// Corner radius of the screen as a share of its shorter side.
    let corner: CGFloat
    /// Side of the monkey's square, and the point on the device's edge it looks over.
    let monkey: CGFloat
    let monkeyAt: CGPoint

    /// Whether the words stand beside the device instead of above it.
    let wide: Bool

    var line: CGFloat { note * 0.13 }

    init(device: String, canvas: CGSize, capture: CGSize, video: Bool) {
        self.canvas = canvas
        let w = canvas.width, h = canvas.height
        if device == "duo", capture.width > capture.height {
            // Unfolded, the device takes the width of the page.
            wide = false
            screenWidth = w * 0.77
            text = CGRect(x: w * 0.055, y: h * 0.034, width: w * 0.89, height: h * 0.23)
            headline = w * 0.052
            detail = w * 0.0225
            note = w * 0.0225
            deviceTop = CGPoint(x: w / 2, y: h * 0.32)
            corner = 0.075
            monkey = w * 0.17
            monkeyAt = CGPoint(x: w * 0.8, y: deviceTop.y - w * 0.014)
            return
        }
        if device == "mac" {
            wide = false
            screenWidth = w * 0.84
            text = CGRect(x: w * 0.08, y: h * 0.05, width: w * 0.84, height: h * 0.25)
            headline = w * 0.046
            detail = w * 0.0195
            note = w * 0.0185
            deviceTop = CGPoint(x: w / 2, y: h * 0.345)
            corner = 0
            monkey = w * 0.14
            monkeyAt = CGPoint(x: w * 0.8, y: deviceTop.y - screenWidth * MacWindow.bar)
            return
        }
        if device == "full_screen" {
            // The recording fills the video, and the words are on a card in front of it.
            wide = false
            let unit = min(w, h * 0.6)
            screenWidth = max(w, h * capture.width / capture.height)
            text = CGRect(x: 0, y: 0, width: unit * 0.9, height: 0)
            headline = unit * 0.1
            detail = unit * 0.041
            note = unit * 0.047
            deviceTop = CGPoint(x: w / 2, y: (h - screenWidth * capture.height / capture.width) / 2)
            corner = 0
            monkey = unit * 0.28
            monkeyAt = .zero
            return
        }
        wide = canvas.width > canvas.height
        if device == "duo" {
            screenWidth = w * 0.39
            text = CGRect(x: w * 0.055, y: 0, width: w * 0.42, height: h)
            headline = w * 0.061
            detail = w * 0.0235
            note = w * 0.0205
            deviceTop = CGPoint(x: w * 0.73, y: h * 0.19)
            corner = 0.09
            monkey = w * 0.16
            monkeyAt = CGPoint(x: deviceTop.x + screenWidth * 0.24, y: deviceTop.y - w * 0.014)
            return
        }
        if wide {
            // The device runs off the bottom edge. A video shows nearly all of it.
            screenWidth = video ? h * 0.88 * capture.width / capture.height : w * 0.33
            text = CGRect(x: w * 0.055, y: 0, width: w * 0.55, height: h)
            headline = w * 0.065
            detail = w * 0.0255
            note = w * (video ? 0.018 : 0.026)
            deviceTop = CGPoint(x: w * 0.79, y: h * 0.2)
            corner = 0.09
            monkey = w * 0.15
            monkeyAt = CGPoint(x: deviceTop.x + screenWidth * 0.2, y: deviceTop.y - w * 0.006)
            return
        }
        let tablet = device != "phone" && device != "android_phone"
        // Google Play's phone page is short, so its phone is smaller to show as much.
        let stout = device == "android_phone"
        text = CGRect(x: w * 0.066, y: tablet ? w * 0.056 : h * 0.04, width: w * 0.868, height: h * 0.2)
        headline = w * (tablet ? 0.088 : stout ? 0.105 : 0.113)
        detail = w * (tablet ? 0.031 : stout ? 0.04 : 0.0425)
        note = w * (tablet ? 0.029 : stout ? 0.039 : 0.042)
        let roomy = w * (tablet ? 0.86 : stout ? 0.78 : 0.862)
        // A video has nothing that repeats what happens at the bottom, so it shows the whole screen.
        screenWidth = video ? min(roomy, h * 0.68 * capture.width / capture.height) : roomy
        deviceTop = CGPoint(x: w / 2, y: w * (tablet ? 0.397 : stout ? 0.51 : 0.569))
        corner = tablet ? 0.03 : (device == "phone" ? 0.128 : 0.09)
        monkey = w * (tablet ? 0.245 : stout ? 0.28 : 0.32)
        monkeyAt = CGPoint(x: w * (stout ? 0.77 : 0.8), y: deviceTop.y - w * 0.02)
    }
}

extension Format {
    func placement(_ screen: CGSize) -> Placement {
        Placement(origin: CGPoint(x: deviceTop.x - screenWidth / 2, y: deviceTop.y), scale: screenWidth / screen.width)
    }
}

/// Maps capture pixels to the page.
struct Placement {
    let origin: CGPoint
    let scale: CGFloat

    func callAsFunction(_ rect: CGRect) -> CGRect {
        CGRect(x: origin.x + rect.minX * scale, y: origin.y + rect.minY * scale,
               width: rect.width * scale, height: rect.height * scale)
    }
}

// MARK: - Building blocks

/// The icon's monkey, drawn so its eyes can change. It takes a square of the icon's 1024 units.
struct Monkey: View {
    /// These stand on the baseline, which is too low for an eye. The underscore goes where the icon has it, level
    /// with the foot of the prompt, and the dot level with a dash.
    private static let raised: [String: CGFloat] = ["_": 50, ".": 63]

    let eyes: [String]
    let look: Look
    let size: CGFloat

    var body: some View {
        let unit = size / 1024
        ZStack {
            ForEach([230, 794], id: \.self) { x in
                Circle().frame(width: 230 * unit).position(x: CGFloat(x) * unit, y: 406 * unit)
            }
            Ellipse().frame(width: 602 * unit, height: 582 * unit).position(x: 512 * unit, y: 546 * unit)
            ForEach([(470.0, 245.0, 18.0), (520, 235, 24), (572, 232, 36)], id: \.0) { x, y, angle in
                Capsule().frame(width: 34 * unit, height: 98 * unit).rotationEffect(.degrees(angle))
                    .position(x: x * unit, y: y * unit)
            }
        }
        .foregroundStyle(look.fur)
        .overlay {
            ForEach(Array(eyes.enumerated()), id: \.offset) { index, eye in
                Text(eye).font(Font(Typeface.mono.font(270 * unit, weight: 800) as CTFont)).foregroundStyle(look.eyes)
                    .position(x: (index == 0 ? 386 : 638) * unit, y: (470 - Self.raised[eye, default: 0]) * unit)
            }
        }
        .frame(width: size, height: size)
    }
}

/// The icon's prompt, very large and a little lighter than the ground.
struct Backdrop: View {
    let look: Look
    let canvas: CGSize
    let flipped: Bool

    var body: some View {
        let unit = max(canvas.width, canvas.height) * 0.36
        look.ground.overlay(alignment: .topLeading) {
            Path { path in
                path.move(to: CGPoint(x: canvas.width - unit * 0.55, y: unit * 0.5))
                path.addLine(to: CGPoint(x: canvas.width + unit * 0.35, y: unit * 1.15))
                path.addLine(to: CGPoint(x: canvas.width - unit * 0.55, y: unit * 1.8))
                path.move(to: CGPoint(x: -unit * 0.4, y: canvas.height - unit * 0.42))
                path.addLine(to: CGPoint(x: unit * 0.5, y: canvas.height - unit * 0.42))
            }
            .stroke(look.shape, style: StrokeStyle(lineWidth: unit * 0.3, lineCap: .round, lineJoin: .round))
            .scaleEffect(x: flipped ? -1 : 1)
        }
    }
}

struct Device: View {
    /// Nil in a video, whose screen stays see-through.
    let image: NSImage?
    let screen: CGSize
    let place: Placement
    let kind: String
    let corner: CGFloat

    var body: some View {
        let rect = place(CGRect(origin: .zero, size: screen))
        let short = min(rect.width, rect.height)
        let radius = short * corner
        let bezel = short * (kind == "ipad" || kind == "android_tablet" ? 0.02 : 0.026)
        let edge = bezel * 0.26
        let shell = RoundedRectangle(cornerRadius: radius + bezel + edge, style: .continuous)
        ZStack {
            shell.fill(LinearGradient(colors: [Color(hex: 0x6E7A78), Color(hex: 0x39413F), Color(hex: 0x5B6664)],
                                      startPoint: .topLeading, endPoint: .bottomTrailing))
                .frame(width: rect.width + (bezel + edge) * 2, height: rect.height + (bezel + edge) * 2)
                .compositingGroup()
                .shadow(color: .black.opacity(0.42), radius: bezel * 2.2, y: bezel * 1.5)
            RoundedRectangle(cornerRadius: radius + bezel, style: .continuous).fill(Color.black)
                .frame(width: rect.width + bezel * 2, height: rect.height + bezel * 2)
            Group {
                if let image {
                    Image(nsImage: image).resizable().interpolation(.high)
                } else {
                    Color.black.blendMode(.destinationOut)
                }
            }
            .frame(width: rect.width, height: rect.height)
            .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
            camera(rect.width).frame(width: rect.width, height: rect.height, alignment: .top)
        }
        .position(x: rect.midX, y: rect.midY)
    }

    /// The simulator leaves the camera out of some captures.
    @ViewBuilder private func camera(_ width: CGFloat) -> some View {
        switch kind {
        case "phone":
            Capsule().fill(.black).frame(width: width * 0.216, height: width * 0.084).padding(.top, width * 0.0318)
        case "android_phone", "feature", "promo":
            Circle().fill(.black).frame(width: width * 0.052).padding(.top, width * 0.022)
        default:
            EmptyView()
        }
    }
}

/// A window on a Mac, whose app draws everything below the title bar.
struct MacWindow: View {
    /// In points. Must match _macWindowSize in tool/store_screenshot_app.dart.
    private static let width: CGFloat = 1120
    /// Height of the title bar as a share of the window's width.
    static let bar: CGFloat = 32 / width

    let image: NSImage
    let content: CGRect

    var body: some View {
        let point = content.width / Self.width, bar = content.width * Self.bar
        let shape = RoundedRectangle(cornerRadius: 16 * point, style: .continuous)
        VStack(spacing: 0) {
            HStack(spacing: 9 * point) {
                ForEach([0xFF5F57, 0xFEBC2E, 0x28C840] as [UInt32], id: \.self) { color in
                    Circle().fill(Color(hex: color)).frame(width: 14 * point)
                }
            }
            .padding(.leading, 11 * point)
            .frame(width: content.width, height: bar, alignment: .leading)
            .background(Color(hex: 0x23282B))
            .overlay {
                Text("MonkeySSH").font(.system(size: 13 * point, weight: .bold)).foregroundStyle(Color(hex: 0xDFE4E2))
            }
            Image(nsImage: image).resizable().interpolation(.high).frame(width: content.width, height: content.height)
        }
        .clipShape(shape)
        .overlay(shape.strokeBorder(Color.white.opacity(0.24), lineWidth: point))
        .compositingGroup()
        .shadow(color: .black.opacity(0.5), radius: 22 * point, y: 12 * point)
        .position(x: content.midX, y: content.midY - bar / 2)
    }
}

/// A short remark in the margin.
struct Note: View {
    let text: String
    let size: CGFloat

    @MainActor static func extent(_ text: String, _ size: CGFloat) -> CGSize {
        let font = Typeface.inter.font(size, weight: 750)
        let lines = text.components(separatedBy: "\n")
        let width = lines.map { ($0 as NSString).size(withAttributes: [.font: font, .kern: -size * 0.012]).width }.max() ?? 0
        return CGSize(width: width + size * 1.3, height: CGFloat(lines.count) * size * 1.18 + size * 0.86)
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: size * 0.62, style: .continuous)
        Text(text)
            .font(Font(Typeface.inter.font(size, weight: 750) as CTFont))
            .tracking(-size * 0.012)
            .lineSpacing(-size * 0.03)
            .multilineTextAlignment(.center)
            .foregroundStyle(Color.ink)
            .fixedSize()
            .padding(.horizontal, size * 0.65)
            .padding(.vertical, size * 0.43)
            .background(shape.fill(Color.green).overlay(shape.strokeBorder(Color.ink, lineWidth: size * 0.1)))
            .compositingGroup()
            .shadow(color: .black.opacity(0.35), radius: size * 0.42, y: size * 0.24)
    }
}

/// A curved line that ends in a ring on what a note is about.
struct Pointer: View {
    let from: CGPoint
    let to: CGPoint
    let bend: CGFloat
    let width: CGFloat
    /// How much of the line is there, and how big the ring is.
    var drawn: CGFloat = 1
    var ring: CGFloat = 1

    var body: some View {
        let length = max(1, hypot(to.x - from.x, to.y - from.y))
        let control = CGPoint(x: (from.x + to.x) / 2 - (to.y - from.y) / length * bend,
                              y: (from.y + to.y) / 2 + (to.x - from.x) / length * bend)
        let line = Path { path in
            path.move(to: from)
            path.addQuadCurve(to: to, control: control)
        }.trimmedPath(from: 0, to: drawn)
        ZStack {
            line.stroke(Color.ink, style: StrokeStyle(lineWidth: width * 2.3, lineCap: .round))
            Circle().fill(Color.ink).frame(width: width * 5 * ring, height: width * 5 * ring).position(to)
            line.stroke(Color.green, style: StrokeStyle(lineWidth: width, lineCap: .round))
            Circle().fill(Color.green).frame(width: width * 3.6 * ring, height: width * 3.6 * ring).position(to)
        }
    }
}

/// A note, and the line to what it is about if it is about anything in particular.
struct Remark: View {
    let text: String
    let center: CGPoint
    let target: CGPoint
    let bend: CGFloat
    let size: CGFloat
    let line: CGFloat
    /// 0: not there yet. 1: there. 2: gone again.
    var stage: CGFloat = 1

    var body: some View {
        let left = max(0, stage - 1), scale = stage < 1 ? overshoot(ramp(stage, 0, 0.55)) : 1 - left
        Pointer(from: center, to: target, bend: bend, width: line,
                drawn: stage < 1 ? ramp(stage, 0.25, 0.7) : 1 - left,
                ring: stage < 1 ? overshoot(ramp(stage, 0.6, 1)) : 1 - left)
        Note(text: text, size: size).scaleEffect(max(0.001, scale)).position(center)
    }
}

/// How far `value` is from `start` to `end`, from 0 to 1.
func ramp(_ value: CGFloat, _ start: CGFloat, _ end: CGFloat) -> CGFloat {
    min(1, max(0, (value - start) / (end - start)))
}

/// Eases to 1, a little past it and back.
func overshoot(_ value: CGFloat) -> CGFloat {
    let rest = value - 1
    return 1 + 2.70158 * rest * rest * rest + 1.70158 * rest * rest
}

/// An outline around part of the app.
struct Outline: View {
    let rect: CGRect
    let line: CGFloat
    let radius: CGFloat

    var body: some View {
        RoundedRectangle(cornerRadius: radius, style: .continuous)
            .strokeBorder(Color.green, lineWidth: line)
            .frame(width: rect.width, height: rect.height)
            .position(x: rect.midX, y: rect.midY)
    }
}

/// A piece of the app, cut from the capture and held out in front of the device.
struct Lifted: View {
    let capture: Capture
    let source: CGRect
    let width: CGFloat
    let radius: CGFloat
    let line: CGFloat

    var body: some View {
        let scale = width / source.width
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        Image(nsImage: capture.image).resizable().interpolation(.high)
            .frame(width: capture.size.width * scale, height: capture.size.height * scale)
            .offset(x: -source.minX * scale, y: -source.minY * scale)
            .frame(width: width, height: source.height * scale, alignment: .topLeading)
            .clipShape(shape)
            .overlay(shape.strokeBorder(Color.green, lineWidth: line))
            .compositingGroup()
            .shadow(color: .black.opacity(0.6), radius: line * 7, y: line * 4)
    }
}

/// Marks a page about something that needs the subscription, as App Review asks.
struct ProBadge: View {
    let look: Look
    let size: CGFloat

    var body: some View {
        Text("Included in MonkeySSH Pro")
            .font(Font(Typeface.inter.font(size, weight: 700) as CTFont))
            .foregroundStyle(look.ground)
            .fixedSize()
            .padding(.horizontal, size * 0.75)
            .padding(.vertical, size * 0.36)
            .background(Capsule().fill(look.headline))
    }
}

/// A headline and its detail.
struct Words: View {
    let copy: Copy
    let look: Look
    /// The largest size of the headline, which gets smaller until every line fits.
    let headline: CGFloat
    let detail: CGFloat
    let width: CGFloat
    /// Leaves room for the monkey beside the detail.
    let detailWidth: CGFloat
    /// How far each line of the headline has come in, and then the detail.
    var shown: [CGFloat] = []

    private var lines: [String] { copy.headline.components(separatedBy: "\n") }

    @MainActor private var size: CGFloat {
        let font = Typeface.inter.font(headline, weight: 850)
        let widest = lines.map {
            ($0 as NSString).size(withAttributes: [.font: font, .kern: -headline * 0.035]).width
        }.max() ?? 1
        return min(1, width / widest) * headline
    }

    var body: some View {
        VStack(alignment: .leading, spacing: detail * 0.62) {
            if copy.pro { ProBadge(look: look, size: detail * 0.8) }
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(lines.enumerated()), id: \.offset) { index, line in
                    slide(index, size) {
                        Text(line)
                            .font(Font(Typeface.inter.font(size, weight: 850) as CTFont))
                            .tracking(-size * 0.035)
                            .foregroundStyle(look.headline)
                            .fixedSize()
                    }
                }
            }
            slide(lines.count, detail) {
                Text(copy.detail)
                    .font(Font(Typeface.inter.font(detail, weight: 520) as CTFont))
                    .tracking(-detail * 0.008)
                    .lineSpacing(detail * 0.12)
                    .foregroundStyle(look.detail)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(width: detailWidth, alignment: .leading)
            }
        }
    }

    private func slide(_ index: Int, _ size: CGFloat, @ViewBuilder _ line: () -> some View) -> some View {
        let stage = index < shown.count ? shown[index] : 1
        return line().opacity(ramp(stage, 0, 0.4)).offset(y: (1 - overshoot(stage)) * size * 0.8)
    }
}

struct Heading: View {
    let copy: Copy
    let look: Look
    let format: Format
    var shown: [CGFloat] = []

    var body: some View {
        Words(copy: copy, look: look, headline: format.headline, detail: format.detail, width: format.text.width,
              detailWidth: format.text.width * (format.wide ? 1 : 0.7), shown: shown)
            .frame(width: format.text.width, height: format.text.height, alignment: format.wide ? .leading : .topLeading)
            .position(x: format.text.midX, y: format.text.midY)
    }
}

// MARK: - Pages

/// What a scene adds around the device. Rectangles are on the page unless they say otherwise.
@MainActor
struct Composer {
    let device: String
    let capture: Capture
    let format: Format
    let place: Placement

    var canvas: CGRect { CGRect(origin: .zero, size: format.canvas) }
    var screen: CGRect { place(CGRect(origin: .zero, size: capture.size)) }
    var note: CGFloat { format.note }
    /// Whether the app shows its windows beside the chat, as it does on a wide screen.
    var hasSidebar: Bool {
        guard let waiting = capture.all("waiting").first else { return false }
        return waiting.maxX < capture.size.width / 2
    }

    /// Keeps a rectangle of this size, centered near `center`, on the page.
    private func fit(_ size: CGSize, _ center: CGPoint) -> CGRect {
        let margin = note * 0.6
        let x = min(max(center.x, margin + size.width / 2), canvas.width - margin - size.width / 2)
        let y = min(max(center.y, margin + size.height / 2), canvas.height - margin - size.height / 2)
        return CGRect(x: x - size.width / 2, y: y - size.height / 2, width: size.width, height: size.height)
    }

    /// A note at `center`, or as close to it as the page allows, with a line to `target`.
    func remark(_ text: String, at center: CGPoint, to target: CGPoint, bend: CGFloat = 0) -> Remark {
        let rect = fit(Note.extent(text, note), center)
        return Remark(text: text, center: CGPoint(x: rect.midX, y: rect.midY), target: target, bend: bend * note,
                      size: note, line: format.line)
    }

    /// Lifts part of the app out of the device. Returns where it lands as well, for notes about it.
    private func lift(_ source: CGRect, width: CGFloat, center: CGPoint, radius: CGFloat = 0.5) -> (some View, Placement) {
        let scale = width / source.width
        let rect = fit(CGSize(width: width, height: source.height * scale), center)
        let view = Lifted(capture: capture, source: source, width: width, radius: note * radius, line: format.line * 0.9)
            .position(x: rect.midX, y: rect.midY)
        return (view, Placement(origin: CGPoint(x: rect.minX - source.minX * scale, y: rect.minY - source.minY * scale),
                                scale: scale))
    }

    func notes(_ scene: String) throws -> AnyView {
        switch scene {
        case "chat": return try chat()
        case "approval": return try approval()
        case "handoff": return try handoff()
        case "windows": return try windows()
        case "home": return try home()
        case "preview": return try preview()
        case "terminal": return try terminal()
        case "trust": return try trust()
        default: throw Problem("No page is designed for the scene \(scene)")
        }
    }

    private func chat() throws -> AnyView {
        // The agent words its answer anew on every run, but the app always shows the context use below it.
        let usage = try capture.text("context", last: true)
        let result = place(capture.text(above: usage) ?? usage)
        if device == "mac" {
            // The window ends below the answer, but what the agent did fits in one wide row.
            guard let row = capture.widget(named: "acp-tool-group-header"), let did = capture.last(in: row, where: "run") else {
                throw Problem("The chat page does not say what the agent ran")
            }
            let end = place(did), text = "Found it. Fixed it. Tested it."
            return AnyView(remark(text, at: CGPoint(x: end.maxX + note * 1.7 + Note.extent(text, note).width / 2, y: end.midY),
                                  to: CGPoint(x: end.maxX + note * 0.5, y: end.midY)))
        }
        return AnyView(ZStack(alignment: .topLeading) {
            // Unfolded, iPhone Duo is short: below the answer there is no room, but beside it the list has some.
            let short = device == "duo"
            remark("Found it. Fixed it. Tested it.",
                   at: short ? CGPoint(x: result.minX - note * 8.6, y: result.midY)
                       : CGPoint(x: result.midX + note * 2, y: result.maxY + note * 3.4),
                   to: short ? CGPoint(x: result.minX - note * 0.3, y: result.midY)
                       : CGPoint(x: result.minX + result.width * 0.42, y: result.maxY + note * 0.1), bend: 0.6)
            if hasSidebar, let end = capture.find("New window").map({ place($0) }),
               end.maxY + note * 8 < canvas.maxY {
                remark("The rest of the staff", at: CGPoint(x: screen.minX + note * 5.6, y: end.maxY + note * 6),
                       to: CGPoint(x: end.minX + note * 2.4, y: end.minY - note * 0.5), bend: 0.8)
            }
        })
    }

    private func approval() throws -> AnyView {
        let yes = try capture.text("Yes", last: true), command = try capture.text("npm run deploy", last: true)
        guard let card = capture.widget(around: yes, prefix: "session:"), let title = capture.title(in: card) else {
            throw Problem("The approval page has no card")
        }
        let gap = place(card)
        // On a Mac the card has only part of the window.
        let mac = device == "mac"
        let (view, at) = lift(card, width: min(canvas.width - note * 1.6, mac ? gap.width * 1.2 : screen.width * 1.1),
                              center: CGPoint(x: mac ? gap.midX : screen.midX, y: min(gap.minY - note * 1.6, canvas.maxY - note * 7)))
        let button = at(yes)
        return AnyView(ZStack(alignment: .topLeading) {
            // The card left the app, so the app has a gap where it was.
            Rectangle().fill(capture.color(at: CGPoint(x: card.minX - 4, y: card.midY))).frame(width: gap.width + 4, height: gap.height + 4)
                .position(x: gap.midX, y: gap.midY)
            view
            // The banner is too low for more than one note.
            if device != "feature" {
                remark("Exactly this", at: CGPoint(x: at(card).maxX - note * 3.2, y: at(title).maxY + note * 1.1),
                       to: CGPoint(x: at(command).maxX + note * 0.5, y: at(command).midY), bend: 0.5)
            }
            remark("You have the last word", at: CGPoint(x: button.midX + note * 6, y: button.maxY + note * 3.6),
                   to: CGPoint(x: button.midX, y: button.maxY + note * 0.35), bend: 1)
        })
    }

    private func handoff() throws -> AnyView {
        let codex = try capture.text("Codex ·"), usage = try capture.text("context", last: true)
        guard let row = capture.widget(around: codex, prefix: "subagent-child"), let answer = capture.text(above: usage) else {
            throw Problem("The handoff page shows no work of another agent")
        }
        let gap = place(row), result = place(answer)
        let (view, at) = lift(row, width: gap.width * 1.1, center: CGPoint(x: gap.midX, y: gap.midY))
        let name = at(codex), model = CGPoint(x: name.minX + name.height * 7.8, y: name.midY)
        // A wide row has room for the note. On a phone it goes over the tool calls, whose names are for machines.
        let work = "Did the actual work", beside = at(row).maxX - model.x > Note.extent(work, note).width + note * 4.5
        return AnyView(ZStack(alignment: .topLeading) {
            view
            remark(work, at: beside ? CGPoint(x: (model.x + at(row).maxX) / 2 - note * 0.6, y: at(row).midY)
                       : CGPoint(x: at(row).maxX - note * 5.4, y: at(row).minY - note * 1.3),
                   to: model, bend: beside ? 0 : -1)
            remark("Wrote the status update", at: CGPoint(x: result.midX + note * 1.5, y: result.maxY + note * 3.6),
                   to: CGPoint(x: result.minX + result.width * (beside ? 0.62 : 0.36), y: result.maxY + note * 0.1), bend: 0.6)
        })
    }

    private func windows() throws -> AnyView {
        let waiting = place(try capture.text("waiting"))
        let idle = capture.all("idle").map { place($0) }.last { $0.maxY < canvas.maxY - note * 3 }
        guard let idle else { throw Problem("No agent on the windows page is idle") }
        if hasSidebar {
            // The chat beside the list leaves room below its answer.
            let answer = place(try capture.text("pass", last: true)), mac = device == "mac"
            return AnyView(ZStack(alignment: .topLeading) {
                // The answer is wider on a Mac, so the line comes from below it.
                remark("Needs an adult", at: CGPoint(x: mac ? answer.minX + note * 8 : answer.midX, y: answer.maxY + note * (mac ? 4.6 : 4)),
                       to: CGPoint(x: waiting.maxX + note * 0.6, y: waiting.midY), bend: mac ? -3 : 2)
                remark("Slacking", at: CGPoint(x: answer.midX - note * 2, y: max(answer.maxY + note * 8, idle.midY + note * 2)),
                       to: CGPoint(x: idle.maxX + note * 0.6, y: idle.midY), bend: 1)
            })
        }
        return AnyView(ZStack(alignment: .topLeading) {
            remark("Needs an adult", at: CGPoint(x: waiting.minX - note * 5, y: waiting.minY - note * 7),
                   to: CGPoint(x: waiting.midX, y: waiting.minY - note * 0.2), bend: -1)
            // Over the close buttons, clear of the titles, which each agent picks for itself.
            remark("Slacking", at: CGPoint(x: canvas.maxX - note * 2.4, y: idle.maxY + note * 2.4),
                   to: CGPoint(x: idle.midX, y: idle.maxY + note * 0.2), bend: 0.8)
        })
    }

    private func home() throws -> AnyView {
        let asks = try capture.text("permission"), resume = place(try capture.text("Continue where you left off"))
        let title = place(capture.text(above: asks) ?? asks)
        // A wide row has room for the note. On a phone it goes above, clear of the title.
        let beside = canvas.maxX - title.maxX > note * 13
        // iPhone Duo shows the request in a second pane, which has room below it.
        let below = title.minX > resume.maxX
        let wants = below ? CGPoint(x: title.midX - note * 4, y: title.maxY + note * 5)
            : beside ? CGPoint(x: canvas.maxX, y: title.maxY + note * 0.8)
            : CGPoint(x: screen.maxX - note * 5, y: title.minY - note * 5.4)
        return AnyView(ZStack(alignment: .topLeading) {
            remark("One of them wants a word", at: wants,
                   to: below ? CGPoint(x: title.midX, y: title.maxY) : CGPoint(x: title.maxX + note * 0.5, y: title.midY),
                   bend: beside ? 0.3 : 1.2)
            // A Mac's row has room for it, and what is below should stay in view.
            let seat = device == "mac" ? CGPoint(x: resume.maxX + note * 8, y: resume.maxY + note * 0.6)
                : CGPoint(x: min(screen.maxX - note * 5, resume.maxX + note * 5), y: resume.maxY + note * 3.4)
            remark("Your seat's still warm", at: seat, to: CGPoint(x: resume.maxX + note * 0.5, y: resume.midY),
                   bend: device == "mac" ? 0.2 : 0.8)
        })
    }

    private func preview() throws -> AnyView {
        // A web page has no marks, but only the discount is this green.
        guard let discount = capture.area(red: 0x1F, green: 0x7A, blue: 0x4D).map({ place($0) }) else {
            throw Problem("The shop on the preview page shows no discount")
        }
        if device == "mac" {
            // The shop leaves the sides of a wide window empty, and the window ends just below the discount.
            return AnyView(remark("Told you it was fixed", at: CGPoint(x: discount.maxX + note * 8.6, y: discount.midY - note * 2.4),
                                  to: CGPoint(x: discount.maxX + note * 0.5, y: discount.midY), bend: -0.8))
        }
        // Comes up along the right edge, so it crosses neither the total nor the label.
        return AnyView(remark(
            "Told you it was fixed", at: CGPoint(x: discount.maxX - note * 3, y: discount.maxY + note * 9),
            to: CGPoint(x: discount.maxX + note * 0.35, y: discount.midY), bend: 3.6))
    }

    private func terminal() throws -> AnyView {
        if device == "mac" {
            // Nobody had to look for the Esc key here, and the row with the title has more room than the code.
            let title = place(try capture.text("· vim"))
            return AnyView(remark("Blink twice if you're stuck", at: CGPoint(x: title.maxX + note * 11, y: title.minY),
                                  to: CGPoint(x: title.maxX + note * 0.5, y: title.midY), bend: 0.3))
        }
        let escape = place(try capture.text("Esc"))
        // A propped-up iPhone Duo has little terminal to spare, but a gap between the keys and the keyboard.
        let below = device == "duo"
        return AnyView(remark(
            "Look what we found", at: CGPoint(x: escape.midX + note * 7, y: escape.midY + note * (below ? 4.4 : -5.6)),
            to: CGPoint(x: escape.midX, y: below ? escape.maxY + note * 0.5 : escape.minY - note * 0.2), bend: 1))
    }

    /// Facts for people who read the fine print, how far from the middle they go, and how crooked.
    static let facts: [(String, CGFloat, Double)] = [
        ("Keys stay on your device", -0.13, -4), ("No sign-up", 0.27, 3),
        ("MIT licensed. Go snoop.", -0.14, 2.5), ("Analytics off by default", 0.1, -2.5),
        ("Nobody in the middle", -0.1, 3),
    ]

    /// The facts are stuck on like stickers.
    private func trust() throws -> AnyView {
        let top = place(try capture.text("RSA")).maxY + note * 4, row = note * 3.5
        let facts = Self.facts
        if device == "mac" {
            // Leave space for the rotated bottom row, five note sizes below the origin.
            let originY = min(top, canvas.maxY - 7.5 * note)
            let spots: [CGPoint] = [.init(x: -0.27, y: 0.2), .init(x: 0.34, y: -0.8), .init(x: 0.075, y: 1.3),
                                    .init(x: -0.24, y: 4.7), .init(x: 0.31, y: 5)]
            return AnyView(ZStack(alignment: .topLeading) {
                ForEach(Array(zip(facts, spots).enumerated()), id: \.offset) { _, sticker in
                    let (fact, spot) = sticker
                    Note(text: fact.0, size: note * 1.22).rotationEffect(.degrees(fact.2))
                        .position(x: screen.midX + screen.width * spot.x, y: originY + note * spot.y)
                }
            })
        }
        // iPhone Duo's outer display is short.
        let fitting = facts.prefix(Int((canvas.maxY - top) / row + 0.6))
        return AnyView(ZStack(alignment: .topLeading) {
            ForEach(Array(fitting.enumerated()), id: \.offset) { index, fact in
                Note(text: fact.0, size: note * 1.22).rotationEffect(.degrees(fact.2))
                    .position(x: screen.midX + screen.width * fact.1, y: top + CGFloat(index) * row)
            }
        })
    }
}

@MainActor
private func render(_ page: Jobs.Page) throws {
    let look = try page.copy.look(), canvas = CGSize(width: page.size[0], height: page.size[1])
    let capture = try Capture(page.raw)
    let format = Format(device: page.device, canvas: canvas, capture: capture.size, video: false)
    let place = format.placement(capture.size)
    let notes = try Composer(device: page.device, capture: capture, format: format, place: place).notes(page.copy.scene)
    let view = ZStack(alignment: .topLeading) {
        Backdrop(look: look, canvas: canvas, flipped: page.copy.scene.count % 2 == 0)
        // Peeks over the top edge, with its eyes just clear of the frame.
        Monkey(eyes: page.copy.eyes, look: look, size: format.monkey)
            .position(x: format.monkeyAt.x, y: format.monkeyAt.y - format.monkey * 0.19)
        if page.device == "mac" {
            MacWindow(image: capture.image, content: place(CGRect(origin: .zero, size: capture.size)))
        } else {
            Device(image: capture.image, screen: capture.size, place: place, kind: page.device, corner: format.corner)
        }
        Heading(copy: page.copy, look: look, format: format)
        notes
    }
    // The stores reject an alpha channel in a picture.
    let bitmap = try draw(view, canvas, CGImageAlphaInfo.noneSkipLast.rawValue)
    let data = NSBitmapImageRep(cgImage: bitmap.makeImage()!).representation(using: .png, properties: [:])!
    try data.write(to: URL(fileURLWithPath: page.output))
}

/// Draws a view in sRGB, with the pixel format that [layout] says.
@MainActor
func draw(_ view: some View, _ canvas: CGSize, _ layout: UInt32) throws -> CGContext {
    let renderer = ImageRenderer(
        content: view.frame(width: canvas.width, height: canvas.height, alignment: .topLeading)
            .clipped().compositingGroup().environment(\.colorScheme, .light))
    renderer.scale = 1
    guard let image = renderer.cgImage, image.width == Int(canvas.width), image.height == Int(canvas.height),
          let bitmap = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
                                 bytesPerRow: image.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: layout)
    else { throw Problem("Couldn't render a page of \(canvas)") }
    bitmap.draw(image, in: CGRect(origin: .zero, size: canvas))
    return bitmap
}

@main
struct RenderStoreScreenshots {
    @MainActor
    static func main() {
        do {
            guard CommandLine.arguments.count == 2 else { throw Problem("Usage: render_store_screenshots <jobs.json>") }
            let jobs = try JSONDecoder().decode(Jobs.self, from: Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1])))
            try Typeface.load(URL(fileURLWithPath: jobs.fonts))
            for page in jobs.pages ?? [] { try autoreleasepool { try render(page) } }
            if let film = jobs.film { try Projector(film).run() }
        } catch {
            FileHandle.standardError.write(Data("error: \(error)\n".utf8))
            exit(1)
        }
    }
}
