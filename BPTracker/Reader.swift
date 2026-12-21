import Foundation
import CoreGraphics

struct Reading: Identifiable {
    let id = UUID()
    var sys: Int?
    var dia: Int?
    var pulse: Int?
    var date: Date = .now
}

/// The app's entry limits for a reading. They catch typos and misreads; they are not medical ranges,
/// so a value inside `usual…` can still be unhealthy. Outside the hard ranges a reading can't be saved;
/// outside the usual ones the form only asks to check the value.
enum Limits {
    static let sys = 50...300, dia = 20...250, pulse = 25...250   // diastolic up to 250: some monitors report 215
    static let usualSys = 80...200, usualDia = 40...130, usualPulse = 40...150
    static let usualGap = 15...100   // systolic minus diastolic; outside this a digit is often mistyped

    static func allows(sys: Int, dia: Int, pulse: Int?) -> Bool {
        validate(sys: String(sys), dia: String(dia), pulse: pulse.map(String.init) ?? "").values != nil
    }
}

enum Field: Hashable { case sys, dia, pulse, gap }

enum Issue: Hashable {
    // errors: the reading can't be saved
    case missing, notANumber, below(Int), above(Int), sysNotAboveDia
    // warnings: possible, but worth a second look
    case unusuallyLow, unusuallyHigh, unusualGap

    var isError: Bool {
        switch self {
        case .missing, .notANumber, .below, .above, .sysNotAboveDia: true
        case .unusuallyLow, .unusuallyHigh, .unusualGap: false
        }
    }
}

struct Validation {
    /// At most one issue per field; an error always wins over a warning.
    var issues: [Field: Issue] = [:]
    /// The values to save, or nil while any field has an error.
    var values: (sys: Int, dia: Int, pulse: Int?)?
}

enum Parsed: Equatable { case empty, number(Int), invalid }

/// Whole-input parse of a typed value: digits only (any script's decimal digits), surrounding spaces ignored.
/// Nothing is trimmed or corrected, so "1200" stays 1200 and "-120" or "1.5" is invalid.
func parse(_ text: String) -> Parsed {
    let trimmed = text.trimmingCharacters(in: .whitespaces)
    if trimmed.isEmpty { return .empty }
    // decimal digits only: a Roman numeral or a fraction also has a numeric value
    guard trimmed.allSatisfy({ $0.unicodeScalars.count == 1 && $0.unicodeScalars.first!.properties.numericType == .decimal }) else { return .invalid }
    let digits = trimmed.drop { $0.wholeNumberValue == 0 }
    if digits.count > 6 { return .number(.max) }   // far above any limit; avoids Int overflow on a long paste
    return .number(digits.reduce(0) { $0 * 10 + $1.wholeNumberValue! })
}

/// Checks the three form fields. SYS and DIA are required, pulse is optional (empty is fine, text that isn't a number is not).
func validate(sys sysText: String, dia diaText: String, pulse pulseText: String) -> Validation {
    var result = Validation()
    func check(_ text: String, _ field: Field, required: Bool, hard: ClosedRange<Int>, usual: ClosedRange<Int>) -> Int? {
        switch parse(text) {
        case .empty: if required { result.issues[field] = .missing }; return nil
        case .invalid: result.issues[field] = .notANumber; return nil
        case .number(let n):
            if n < hard.lowerBound { result.issues[field] = .below(hard.lowerBound); return nil }
            if n > hard.upperBound { result.issues[field] = .above(hard.upperBound); return nil }
            if n < usual.lowerBound { result.issues[field] = .unusuallyLow }
            if n > usual.upperBound { result.issues[field] = .unusuallyHigh }
            return n
        }
    }
    let sys = check(sysText, .sys, required: true, hard: Limits.sys, usual: Limits.usualSys)
    let dia = check(diaText, .dia, required: true, hard: Limits.dia, usual: Limits.usualDia)
    let pulse = check(pulseText, .pulse, required: false, hard: Limits.pulse, usual: Limits.usualPulse)
    if let sys, let dia {   // both in range, so the subtraction can't overflow
        if sys <= dia { result.issues[.gap] = .sysNotAboveDia }
        else if !Limits.usualGap.contains(sys - dia) { result.issues[.gap] = .unusualGap }
    }
    if let sys, let dia, !result.issues.values.contains(where: \.isError) {
        result.values = (sys, dia, pulse)
    }
    return result
}

/// Reads SYS / DIA / pulse from a photo of a home blood pressure monitor's LCD.
/// Nothing printed on the monitor is read, so its language and labels don't matter: the display is recognised by its shape,
/// two right-aligned 7-segment numbers of one height stacked on each other, with the pulse below them.
func readDisplay(_ image: CGImage) -> Reading {
    // The size of the display in the photo is unknown, so look for digits at a range of sizes. A real number is found
    // at several of them, with and without the LCD frame stripped; count how often each was seen.
    let sizes = Array(sequence(first: 0.07 * CGFloat(image.height), next: { $0 * 1.12 }).prefix { $0 < 0.4 * CGFloat(image.height) })
    var found = [[Number]](repeating: [], count: 2 * sizes.count)
    found.withUnsafeMutableBufferPointer { out in   // on all cores: a live scan needs several reads a second
        DispatchQueue.concurrentPerform(iterations: out.count) { i in
            out[i] = numbers(in: image, pitch: sizes[i / 2], stripFrame: i % 2 == 1)
        }
    }
    var seen: [Number] = []
    for n in found.joined() {
        if let i = seen.firstIndex(where: { $0.value == n.value && $0.sameSpot(as: n) }) { seen[i].votes += 1 } else { seen.append(n) }
    }
    /// Never guess: a number only counts if it was seen more than once (misreads rarely repeat) and no other possible
    /// value was read even half as often in the same place.
    func undisputed(_ n: Number, _ possible: ClosedRange<Int>) -> Bool {
        n.votes > 1 && !seen.contains { $0.value != n.value && possible.contains($0.value) && $0.sameSpot(as: n) && 2 * $0.votes >= n.votes }
    }
    let sysRange = 60...260, diaRange = 30...160, pulseRange = 30...200

    var best: (sys: Number, dia: Number)?
    for s in seen where sysRange.contains(s.value) {
        for d in seen where diaRange.contains(d.value) && d.value < s.value && d.isBelow(s) && abs(d.box.height - s.box.height) < 0.2 * s.box.height {
            if best.map({ s.votes + d.votes > $0.sys.votes + $0.dia.votes }) ?? true { best = (s, d) }
        }
    }
    guard let (sys, dia) = best, undisputed(sys, sysRange), undisputed(dia, diaRange) else { return Reading() }
    let pulse = seen.filter { pulseRange.contains($0.value) && $0.isBelow(dia) && $0.box.height > 0.4 * dia.box.height && $0.box.height < 1.15 * dia.box.height }
        .max { $0.votes < $1.votes }
    return Reading(sys: sys.value, dia: dia.value, pulse: pulse.flatMap { undisputed($0, pulseRange) ? $0.value : nil })
}

/// Adds up the readings of successive video frames.
struct LiveScan {
    /// What to show: the latest values read. A frame that couldn't be read doesn't clear them.
    private(set) var reading = Reading()
    private var agreeing = 0

    /// True once three frames agreed on all three values. Without a pulse it never ends by itself: the next frame may have it.
    mutating func add(_ r: Reading) -> Bool {
        guard r.sys != nil, r.dia != nil else { return false }
        let samePressure = r.sys == reading.sys && r.dia == reading.dia
        if samePressure && r.pulse == nil { return false }   // keep a pulse an earlier frame had
        agreeing = samePressure && r.pulse == reading.pulse ? agreeing + 1 : 1
        reading = r
        return r.pulse != nil && agreeing == 3
    }
}

/// A 7-segment number found in the photo; `box` is in image pixels.
private struct Number {
    let value: Int, box: CGRect
    var votes = 1

    func sameSpot(as o: Number) -> Bool { abs(box.maxX - o.box.maxX) < 0.3 * box.height && abs(box.midY - o.box.midY) < 0.3 * box.height }

    /// The next row of the same display: right-aligned with `o`, directly under it.
    func isBelow(_ o: Number) -> Bool {
        abs(box.maxX - o.box.maxX) < 0.3 * o.box.height && (0.6...1.6).contains((box.midY - o.box.midY) / o.box.height)
    }
}

/// Every 2–3 digit 7-segment number in the photo, for display rows about `pitch` pixels apart: every other size scales with it.
private func numbers(in image: CGImage, pitch: CGFloat, stripFrame: Bool) -> [Number] {
    // The threshold window also sets how far the dark LCD bezel bleeds inward; wider welds tall digits to it (Omron M2 Plus).
    let bitmap = Bitmap(image, scale: min(3, 110 / pitch), window: Int(0.25 * pitch), maxDigit: Int(1.3 * pitch), stripFrame: stripFrame)
    let s = bitmap.scale, unit = pitch * s, rx = max(1, Int(0.01 * unit)), ry = max(1, Int(0.035 * unit))   // vertical: joins a digit's segments, not neighbours
    let ink = bitmap.blobs(dilatedBy: rx, ry)
    let blobs = ink
        .filter { $0.height > 0.4 * unit && $0.height < 1.1 * unit && $0.width > 0.11 * unit && $0.width < 1.1 * $0.height }
        .sorted { $0.maxX > $1.maxX }
    var found: [Number] = []
    for (i, last) in blobs.enumerated() {
        // Walk left from the last digit. A 1 sits at the right of its cell, so right edges are evenly spaced;
        // it has no top or bottom segment, so it is shorter than its neighbours.
        var run = [last]
        let h = last.height
        for b in blobs[(i + 1)...] where run.count < 3 && abs(b.height - h) < 0.22 * h && abs(b.midY - run.last!.midY) < 0.12 * h {
            let step = run.last!.maxX - b.maxX
            if step > 0.35 * h && step < 0.95 * h { run.append(b) }
        }
        // Ink where the next digit would be, but not shaped like one: a broken digit. Without it 190 would read as 90.
        let end = run.last!
        if run.count < 3, ink.contains(where: { b in
            b.height > 0.35 * h && b.minY < end.maxY && b.maxY > end.minY && (0.35 * h...0.95 * h).contains(end.maxX - b.maxX)
        }) { continue }
        let digits = run.reversed().compactMap { bitmap.digit(in: $0.insetBy(dx: CGFloat(rx), dy: CGFloat(ry))) }
        guard run.count > 1, digits.count == run.count else { continue }
        let box = run.reduce(last) { $0.union($1) }
        found.append(Number(value: digits.reduce(0) { $0 * 10 + $1 }, box: box.applying(CGAffineTransform(scaleX: 1 / s, y: 1 / s))))
    }
    return found
}

/// Thresholded image: 1 = dark (lit segment), 0 = background.
/// The threshold is local (mean of a `window`-sized neighbourhood) so a photo spanning plastic, LCD and glare still separates segments.
private struct Bitmap {
    let width: Int, height: Int
    let scale: CGFloat
    private let maxDigit: Int
    private(set) var bits: [UInt8]

    init(_ image: CGImage, scale s: CGFloat, window: Int, maxDigit: Int, stripFrame: Bool) {
        let w = Int(CGFloat(image.width) * s), h = Int(CGFloat(image.height) * s)
        var gray = [UInt8](repeating: 0, count: w * h)
        gray.withUnsafeMutableBytes { buf in
            let ctx = CGContext(data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)!
            ctx.interpolationQuality = .high
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        scale = s; width = w; height = h; self.maxDigit = Int(CGFloat(maxDigit) * s)
        let r = max(2, Int(CGFloat(window) * s))
        var integral = [Int](repeating: 0, count: (w + 1) * (h + 1))
        for y in 0..<h { var row = 0; for x in 0..<w { row += Int(gray[y * w + x]); integral[(y + 1) * (w + 1) + x + 1] = integral[y * (w + 1) + x + 1] + row } }
        bits = [UInt8](repeating: 0, count: w * h)
        for y in 0..<h {
            let y0 = max(0, y - r), y1 = min(h, y + r + 1)
            for x in 0..<w {
                let x0 = max(0, x - r), x1 = min(w, x + r + 1)
                let sum = integral[y1 * (w + 1) + x1] - integral[y0 * (w + 1) + x1] - integral[y1 * (w + 1) + x0] + integral[y0 * (w + 1) + x0]
                // ponytail: fixed 15 % contrast margin; make it adaptive if faint LCDs drop segments
                if Int(gray[y * w + x]) * 100 * (x1 - x0) * (y1 - y0) < sum * 85 { bits[y * w + x] = 1 }
            }
        }
        if stripFrame { eraseLongRuns(self.maxDigit) }
        clearNonDigits()
    }

    /// The LCD frame and shadow edges are straight runs longer than any digit; digits often touch them,
    /// so cut those runs away first or the digits get erased along with the frame.
    private mutating func eraseLongRuns(_ limit: Int) {
        var erase = [Bool](repeating: false, count: bits.count)
        for (lines, length, step, lineStep) in [(height, width, 1, width), (width, height, width, 1)] {
            for line in 0..<lines {
                var start = 0
                for i in 0...length {
                    let dark = i < length && bits[line * lineStep + i * step] == 1
                    if dark { continue }
                    if i - start > limit { for j in start..<i { erase[line * lineStep + j * step] = true } }
                    start = i + 1
                }
            }
        }
        var mask = self
        mask.bits = erase.map { $0 ? 1 : 0 }
        let halo = max(1, limit / 60)   // the frame's ragged edge, so no sliver stays welded to a digit
        for (i, e) in mask.dilated(halo, halo).bits.enumerated() where e == 1 { bits[i] = 0 }
    }

    /// Anything cut off by the photo's edge or bigger than a digit (the LCD frame,
    /// a shadow) is not a digit: erase it before dilation so it can't weld onto the digits.
    private mutating func clearNonDigits() {
        var seen = [Bool](repeating: false, count: bits.count), component: [Int] = []
        for start in 0..<bits.count where bits[start] == 1 && !seen[start] {
            var minX = width, maxX = 0, minY = height, maxY = 0
            component = [start]; seen[start] = true
            var next = 0
            while next < component.count {
                let i = component[next], x = i % width, y = i / width; next += 1
                minX = min(minX, x); maxX = max(maxX, x); minY = min(minY, y); maxY = max(maxY, y)
                for n in [i - 1, i + 1, i - width, i + width] where n >= 0 && n < bits.count && bits[n] == 1 && !seen[n] && abs(n % width - x) <= 1 {
                    seen[n] = true; component.append(n)
                }
            }
            if minX == 0 || minY == 0 || maxX == width - 1 || maxY == height - 1 || maxX - minX > maxDigit || maxY - minY > maxDigit {
                for i in component { bits[i] = 0 }
            }
        }
    }

    /// Box dilation by `rx` × `ry`: separable, via prefix sums, O(pixels) regardless of radius.
    func dilated(_ rx: Int, _ ry: Int) -> Bitmap {
        func dilate(_ src: [UInt8], radius: Int, stride: Int, length: Int, lines: Int, lineStride: Int) -> [UInt8] {
            var out = src
            var prefix = [Int](repeating: 0, count: length + 1)
            for line in 0..<lines {
                let base = line * lineStride
                for i in 0..<length { prefix[i + 1] = prefix[i] + Int(src[base + i * stride]) }
                for i in 0..<length where prefix[min(length, i + radius + 1)] - prefix[max(0, i - radius)] > 0 { out[base + i * stride] = 1 }
            }
            return out
        }
        var d = dilate(bits, radius: rx, stride: 1, length: width, lines: height, lineStride: width)   // rows
        d = dilate(d, radius: ry, stride: width, length: height, lines: width, lineStride: 1)          // columns
        var b = self
        b.bits = d
        return b
    }

    /// Bounding boxes of connected dark regions after a box dilation of `rx` × `ry`.
    func blobs(dilatedBy rx: Int, _ ry: Int) -> [CGRect] {
        var d = dilated(rx, ry).bits
        var rects: [CGRect] = []
        var stack: [Int] = []
        for start in 0..<d.count where d[start] == 1 {
            var minX = width, maxX = 0, minY = height, maxY = 0
            stack.append(start); d[start] = 2
            while let i = stack.popLast() {
                let x = i % width, y = i / width
                minX = min(minX, x); maxX = max(maxX, x); minY = min(minY, y); maxY = max(maxY, y)
                for n in [i - 1, i + 1, i - width, i + width] where n >= 0 && n < d.count && d[n] == 1 && abs(n % width - x) <= 1 {
                    d[n] = 2; stack.append(n)
                }
            }
            rects.append(CGRect(x: minX, y: minY, width: maxX - minX + 1, height: maxY - minY + 1))
        }
        return rects
    }

    /// Fraction of dark pixels in a sub-rectangle of `box` (fractions of its width/height).
    func lit(_ box: CGRect, _ x0: CGFloat, _ x1: CGFloat, _ y0: CGFloat, _ y1: CGFloat) -> Bool {
        let ys = max(0, Int(box.minY + y0 * box.height)), ye = min(height, Int(box.minY + y1 * box.height))
        let xs = max(0, Int(box.minX + x0 * box.width)), xe = min(width, Int(box.minX + x1 * box.width))
        guard ys < ye, xs < xe else { return false }
        var dark = 0
        for y in ys..<ye { for x in xs..<xe { dark += Int(bits[y * width + x]) } }
        return Double(dark) / Double((ye - ys) * (xe - xs)) > 0.25
    }

    /// Decode one 7-segment digit inside `box`. Regions are generous to tolerate the italic slant.
    func digit(in box: CGRect) -> Int? {
        if box.width < 0.4 * box.height { return 1 }
        let pattern = [
            lit(box, 0.3, 0.7, 0.0, 0.18),   // a top
            lit(box, 0.65, 1.0, 0.15, 0.42), // b top-right
            lit(box, 0.65, 1.0, 0.58, 0.85), // c bottom-right
            lit(box, 0.3, 0.7, 0.82, 1.0),   // d bottom
            lit(box, 0.0, 0.35, 0.58, 0.85), // e bottom-left
            lit(box, 0.0, 0.35, 0.15, 0.42), // f top-left
            lit(box, 0.3, 0.7, 0.41, 0.59),  // g middle
        ]
        let table: [[Bool]: Int] = [
            [true, true, true, true, true, true, false]: 0,
            [true, true, false, true, true, false, true]: 2,
            [true, true, true, true, false, false, true]: 3,
            [false, true, true, false, false, true, true]: 4,
            [true, false, true, true, false, true, true]: 5,
            [true, false, true, true, true, true, true]: 6,
            [true, true, true, false, false, false, false]: 7,
            [true, true, true, false, false, true, false]: 7,
            [true, true, true, true, true, true, true]: 8,
            [true, true, true, true, false, true, true]: 9,
        ]
        if let exact = table[pattern] { return exact }
        // ponytail: accept one misread segment; tighten if it starts confusing digits
        let near = table.filter { zip($0.key, pattern).filter { $0 != $1 }.count == 1 }
        return near.count == 1 ? near.first!.value : nil
    }
}
