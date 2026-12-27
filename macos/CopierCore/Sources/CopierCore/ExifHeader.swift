import Foundation

/// Capture date and camera model, read from the first bytes of a photo.
///
/// Cameras write both at the very start of the file. A card is the slow part of a scan,
/// so reading 16 KB (160 KB for a DNG) instead of letting ImageIO open the whole photo is
/// several times faster. Knows JPEG, Fuji RAF, Canon CR3 and the RAW formats that are
/// TIFF files (ARW, NEF, DNG, CR2 …). Everything else is `nil`, and ImageIO reads it.
struct ExifHeader: Equatable {
    /// How much of the file is read.
    static let length = 16 * 1024
    /// DNGs keep the date further back: DJI after 75–95 KB, Lightroom after 130 KB.
    static let tiffLength = 160 * 1024

    var model: String
    /// EXIF `DateTimeOriginal`, e.g. `2026:09:18 14:03:11`.
    var dateTimeOriginal: String

    /// `nil` unless both values are in the part that is read.
    static func read(url: URL) -> ExifHeader? {
        let file = open(url.path, O_RDONLY)
        guard file >= 0 else { return nil }
        defer { close(file) }
        // Without this macOS fetches far more from the card than was asked for.
        _ = fcntl(file, F_RDAHEAD, 0)
        func start(_ length: Int) -> [UInt8] {
            var bytes = [UInt8](repeating: 0, count: length)
            let count = pread(file, &bytes, length, 0)
            return Array(bytes.prefix(max(0, count)))
        }
        let bytes = start(length)
        if let header = parse(bytes) { return header }
        guard bytes.starts(with: Array("II*\0".utf8)) || bytes.starts(with: Array("MM\0*".utf8)) else { return nil }
        return parse(start(tiffLength))
    }

    static func parse(_ bytes: [UInt8]) -> ExifHeader? {
        var parser = Parser(bytes: bytes)
        parser.parseFile()
        guard let model = parser.model, let date = parser.dateTimeOriginal else { return nil }
        return ExifHeader(model: model, dateTimeOriginal: date)
    }
}

/// Every read is checked against the end of `bytes`: a value that lies further back in
/// the file, or a broken offset, reads as `nil`.
private struct Parser {
    let bytes: [UInt8]
    var model: String?
    var dateTimeOriginal: String?

    mutating func parseFile() {
        if matches([0xFF, 0xD8], at: 0) {
            parseJPEG(at: 0)
        } else if matches(Array("FUJIFILM".utf8), at: 0) {
            // The embedded JPEG preview carries the EXIF data.
            if let preview = number(at: 84, bytes: 4) { parseJPEG(at: preview) }
        } else if matches(Array("ftypcrx ".utf8), at: 4) {
            parseCR3()
        } else {
            parseTIFF(at: 0)
        }
    }

    /// Walks the segments up to the one that holds EXIF.
    private mutating func parseJPEG(at start: Int) {
        guard matches([0xFF, 0xD8], at: start) else { return }
        var position = start + 2
        while matches([0xFF], at: position), let size = number(at: position + 2, bytes: 2), size >= 2 {
            if matches([0xE1], at: position + 1), matches(Array("Exif\0\0".utf8), at: position + 4) {
                parseTIFF(at: position + 10)
                return
            }
            position += 2 + size
        }
    }

    /// Canon keeps small TIFF blocks in `moov/uuid`: `CMT1` with the model, `CMT2` with the date.
    private mutating func parseCR3() {
        guard let moov = boxes(from: 0, to: bytes.count).first(where: { $0.type == "moov" }) else { return }
        for uuid in boxes(from: moov.start, to: moov.end) where uuid.type == "uuid" {
            // The box starts with its 16-byte id.
            for box in boxes(from: uuid.start + 16, to: uuid.end) where box.type == "CMT1" || box.type == "CMT2" {
                parseTIFF(at: box.start)
            }
        }
    }

    private func boxes(from start: Int, to end: Int) -> [(type: String, start: Int, end: Int)] {
        var result: [(type: String, start: Int, end: Int)] = []
        var position = start
        while position < end, let size = number(at: position, bytes: 4), size >= 8, position + 8 <= bytes.count {
            let type = String(decoding: bytes[position + 4..<position + 8], as: UTF8.self)
            result.append((type, position + 8, position + size))
            position += size
        }
        return result
    }

    private mutating func parseTIFF(at base: Int) {
        let isLittleEndian = matches([0x49, 0x49, 42, 0], at: base)
        guard isLittleEndian || matches([0x4D, 0x4D, 0, 42], at: base),
              let first = number(at: base + 4, bytes: 4, isLittleEndian)
        else { return }
        if let exif = parseDirectory(at: base + first, base: base, isLittleEndian) {
            _ = parseDirectory(at: base + exif, base: base, isLittleEndian)
        }
    }

    /// Reads one tag directory and returns the offset of the EXIF directory it points to.
    private mutating func parseDirectory(at start: Int, base: Int, _ isLittleEndian: Bool) -> Int? {
        guard let count = number(at: start, bytes: 2, isLittleEndian) else { return nil }
        var exif: Int?
        for index in 0..<count {
            let entry = start + 2 + index * 12
            guard let tag = number(at: entry, bytes: 2, isLittleEndian) else { break }
            switch tag {
            case 0x0110: model = model ?? text(entry: entry, base: base, isLittleEndian)
            case 0x9003: dateTimeOriginal = dateTimeOriginal ?? text(entry: entry, base: base, isLittleEndian)
            case 0x8769: exif = number(at: entry + 8, bytes: 4, isLittleEndian)
            default: break
            }
        }
        return exif
    }

    /// The text of a tag: up to 4 bytes sit in the entry itself, longer ones elsewhere.
    private func text(entry: Int, base: Int, _ isLittleEndian: Bool) -> String? {
        guard number(at: entry + 2, bytes: 2, isLittleEndian) == 2, // type ASCII
              let count = number(at: entry + 4, bytes: 4, isLittleEndian),
              let offset = number(at: entry + 8, bytes: 4, isLittleEndian)
        else { return nil }
        let start = count <= 4 ? entry + 8 : base + offset
        guard start + count <= bytes.count else { return nil }
        let text = String(decoding: bytes[start..<start + count].prefix { $0 != 0 }, as: UTF8.self)
        return text.isEmpty ? nil : text
    }

    private func matches(_ expected: [UInt8], at position: Int) -> Bool {
        position + expected.count <= bytes.count && bytes[position..<position + expected.count].elementsEqual(expected)
    }

    private func number(at position: Int, bytes count: Int, _ isLittleEndian: Bool = false) -> Int? {
        guard position + count <= bytes.count else { return nil }
        let slice = bytes[position..<position + count]
        return isLittleEndian
            ? slice.reversed().reduce(0) { $0 << 8 | Int($1) }
            : slice.reduce(0) { $0 << 8 | Int($1) }
    }
}
