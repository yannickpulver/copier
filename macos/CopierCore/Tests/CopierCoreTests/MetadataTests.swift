import Foundation
import ImageIO
import Testing
@testable import CopierCore

/// Builds synthetic ISOBMFF buffers for the atom-walker tests.
enum AtomBuilder {
    /// `[size][type][payload]`
    static func box(_ type: String, _ payload: Data) -> Data {
        var data = Data()
        let size = UInt32(8 + payload.count)
        data.append(contentsOf: [
            UInt8((size >> 24) & 0xFF), UInt8((size >> 16) & 0xFF),
            UInt8((size >> 8) & 0xFF), UInt8(size & 0xFF),
        ])
        data.append(contentsOf: type.unicodeScalars.map { UInt8($0.value & 0xFF) })
        data.append(payload)
        return data
    }

    static func be32(_ value: Int) -> Data {
        let v = UInt32(value)
        return Data([UInt8((v >> 24) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)])
    }

    static func be16(_ value: Int) -> Data {
        let v = UInt16(value)
        return Data([UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)])
    }

    /// Canon `modl`: [4-byte version/flags][2-byte language][text]
    static func canonModl(_ model: String) -> Data {
        var payload = Data([0, 0, 0, 0])
        payload.append(be16(0))
        payload.append(Data(model.utf8))
        payload.append(0)
        return box("modl", payload)
    }

    /// Classic `©xxx` atom: [2-byte text length][2-byte language][text]
    static func classicText(_ type: String, _ text: String) -> Data {
        let bytes = Data(text.utf8)
        var payload = be16(bytes.count)
        payload.append(be16(0))
        payload.append(bytes)
        return box(type, payload)
    }

    /// iTunes-style ilst entry: [size][key][data box].
    static func ilstEntry(key: String, value: String) -> Data {
        var dataBox = be32(16 + value.utf8.count)
        dataBox.append(Data("data".utf8))
        dataBox.append(be32(1))     // well-known type: UTF-8
        dataBox.append(be32(0))     // locale
        dataBox.append(Data(value.utf8))
        return box(key, dataBox)
    }

    /// `meta` is a full box: 4 bytes of version/flags before its children.
    static func meta(_ children: Data) -> Data {
        var payload = Data([0, 0, 0, 0])
        payload.append(children)
        return box("meta", payload)
    }
}

@Suite("ISOBMFF atom walker")
struct ISOBMFFParserTests {
    @Test("reads a Canon modl atom from moov/udta")
    func canonModl() {
        let udta = AtomBuilder.box("udta", AtomBuilder.canonModl("Canon EOS R5"))
        let moov = AtomBuilder.box("moov", udta)
        var file = AtomBuilder.box("ftyp", Data("qt  ".utf8))
        file.append(moov)

        let tags = ISOBMFFParser.parse(data: file)
        #expect(tags.model == "Canon EOS R5")
        #expect(MetadataExtractor.cleanCameraName(tags.model) == "Canon EOS R5")
    }

    @Test("reads ©mod and ©day from classic user data")
    func classicUdta() {
        var children = AtomBuilder.classicText("©mod", "HERO12 Black")
        children.append(AtomBuilder.classicText("©day", "2026-09-18T10:11:12+0000"))
        let moov = AtomBuilder.box("moov", AtomBuilder.box("udta", children))

        let tags = ISOBMFFParser.parse(data: moov)
        #expect(tags.model == "HERO12 Black")
        #expect(tags.dateString == "2026-09-18T10:11:12+0000")
        #expect(DateParsing.parseFlexible(tags.dateString!) == Date(timeIntervalSince1970: 1_789_726_272))
    }

    @Test("strips the Fujifilm prefix from ©inf")
    func fujiInf() {
        let moov = AtomBuilder.box("moov", AtomBuilder.box("udta", AtomBuilder.classicText("©inf", "FUJIFILM DIGITAL CAMERA X-T5")))
        #expect(ISOBMFFParser.parse(data: moov).model == "X-T5")

        let generic = AtomBuilder.box("moov", AtomBuilder.box("udta", AtomBuilder.classicText("©inf", "DIGITAL CAMERA")))
        #expect(ISOBMFFParser.parse(data: generic).model == nil)
    }

    @Test("reads the DJI ©too encoder tag from moov/udta/meta/ilst")
    func djiEncoder() {
        var ilstChildren = AtomBuilder.ilstEntry(key: "©too", value: "DJI Mavic3Pro")
        ilstChildren.append(AtomBuilder.ilstEntry(key: "©day", value: "2026-09-18T10:11:12Z"))
        let ilst = AtomBuilder.box("ilst", ilstChildren)
        let udta = AtomBuilder.box("udta", AtomBuilder.meta(ilst))
        let moov = AtomBuilder.box("moov", udta)

        let tags = ISOBMFFParser.parse(data: moov)
        #expect(tags.encoder == "DJI Mavic3Pro")
        #expect(tags.model == nil)
        #expect(tags.dateString == "2026-09-18T10:11:12Z")
        #expect(ISOBMFFParser.isDJIEncoder(tags.encoder!))
        #expect(MetadataExtractor.cleanCameraName(tags.encoder) == "DJI Mavic 3 Pro")
    }

    @Test("a file without moov yields nothing")
    func noMoov() {
        #expect(ISOBMFFParser.parse(data: AtomBuilder.box("ftyp", Data("isom".utf8))).isEmpty)
    }
}

@Suite("Camera names")
struct CameraNameTests {
    @Test("maps DJI model codes", arguments: [
        ("FC3582", "DJI Mini 3 Pro"),
        ("L2D-20c", "DJI Mavic 3"),
        ("OW001", "DJI Osmo Nano"),
        ("PP-101", "DJI Osmo Pocket 3"),
        ("RZ001", "Ryze Tello"),
    ])
    func modelCodes(code: String, expected: String) {
        #expect(MetadataExtractor.cleanCameraName(code) == expected)
    }

    @Test("normalizes compact DJI video names", arguments: [
        ("DJI Mavic3Pro", "DJI Mavic 3 Pro"),
        ("DJI Air3S", "DJI Air 3S"),
        ("DJI Mini4Pro", "DJI Mini 4 Pro"),
    ])
    func compactNames(raw: String, expected: String) {
        #expect(MetadataExtractor.cleanCameraName(raw) == expected)
    }

    @Test("keeps ordinary model names and takes the first comma component")
    func plainNames() {
        #expect(MetadataExtractor.cleanCameraName("Canon EOS R5") == "Canon EOS R5")
        #expect(MetadataExtractor.cleanCameraName("ILCE-7M4, something") == "ILCE-7M4")
        #expect(MetadataExtractor.cleanCameraName("  ") == nil)
        #expect(MetadataExtractor.cleanCameraName(nil) == nil)
    }

    @Test("ambiguous Mavic 3 files are upgraded when a Pro is in the batch")
    func ambiguityResolution() {
        func file(_ name: String, camera: String?) -> MediaFile {
            MediaFile(
                name: name,
                url: URL(fileURLWithPath: "/card/\(name)"),
                relativePath: name,
                size: 1,
                camera: camera,
                isMedia: true
            )
        }
        var files = [file("a.jpg", camera: "DJI Mavic 3"), file("b.mp4", camera: "DJI Mavic 3 Pro"), file("c.jpg", camera: "Canon EOS R5")]
        MetadataExtractor.resolveAmbiguousCameras(&files)
        #expect(files.map(\.camera) == ["DJI Mavic 3 Pro", "DJI Mavic 3 Pro", "Canon EOS R5"])

        var alone = [file("a.jpg", camera: "DJI Mavic 3")]
        MetadataExtractor.resolveAmbiguousCameras(&alone)
        #expect(alone[0].camera == "DJI Mavic 3")
    }
}

@Suite("Date parsing")
struct DateParsingTests {
    @Test("EXIF dates use colons and local time")
    func exif() throws {
        let date = try #require(DateParsing.parseExif("2026:09:18 14:03:11"))
        let components = Calendar.current.dateComponents([.year, .month, .day, .hour], from: date)
        #expect(components.year == 2026)
        #expect(components.month == 9)
        #expect(components.day == 18)
        #expect(components.hour == 14)
    }

    @Test("EXIF dates that do not exist yield nil", arguments: [
        "0000:00:00 00:00:00", "2026:02:30 10:00:00", "2026:13:01 10:00:00", "    :  :     :  :  ",
    ])
    func invalidExif(value: String) {
        #expect(DateParsing.parseExif(value) == nil)
    }

    @Test("ISO 8601 with zone")
    func iso() {
        #expect(DateParsing.parseFlexible("2026-09-18T10:11:12Z") == Date(timeIntervalSince1970: 1_789_726_272))
    }

    @Test("garbage yields nil")
    func garbage() {
        #expect(DateParsing.parseFlexible("not a date") == nil)
        #expect(DateParsing.parseFlexible("") == nil)
    }
}

/// Builds photo headers with a model and a capture date.
private enum PhotoBuilder {
    /// A TIFF block. Each entry is a tag with its text; `exif` goes into its own directory.
    static func tiff(_ main: [(Int, String)], exif: [(Int, String)] = [], littleEndian: Bool = true) -> Data {
        func number(_ value: Int, _ count: Int) -> Data {
            let bytes = (0..<count).map { UInt8(value >> (8 * $0) & 0xFF) }
            return Data(littleEndian ? bytes : bytes.reversed())
        }
        func directory(_ entries: [(Int, String)], at start: Int, exifAt: Int?) -> Data {
            let count = entries.count + (exifAt == nil ? 0 : 1)
            var table = number(count, 2)
            var texts = Data()
            let textStart = start + 2 + count * 12 + 4
            for (tag, value) in entries {
                let text = Data(value.utf8) + [0]
                table += number(tag, 2) + number(2, 2) + number(text.count, 4)
                if text.count <= 4 {
                    table += text + Data(count: 4 - text.count)
                } else {
                    table += number(textStart + texts.count, 4)
                    texts += text
                }
            }
            if let exifAt { table += number(0x8769, 2) + number(4, 2) + number(1, 4) + number(exifAt, 4) }
            return table + number(0, 4) + texts
        }
        let magic = Data(littleEndian ? "II".utf8 : "MM".utf8) + number(42, 2) + number(8, 4)
        guard !exif.isEmpty else { return magic + directory(main, at: 8, exifAt: nil) }
        let exifAt = 8 + directory(main, at: 8, exifAt: 0).count
        return magic + directory(main, at: 8, exifAt: exifAt) + directory(exif, at: exifAt, exifAt: nil)
    }

    static func jpeg(_ tiff: Data, before: Data = Data()) -> Data {
        let payload = Data("Exif\0\0".utf8) + tiff
        return Data([0xFF, 0xD8]) + before + Data([0xFF, 0xE1]) + AtomBuilder.be16(payload.count + 2) + payload
    }

    static func segment(_ marker: UInt8, _ payload: Data) -> Data {
        Data([0xFF, marker]) + AtomBuilder.be16(payload.count + 2) + payload
    }
}

@Suite("EXIF header")
struct ExifHeaderTests {
    private let model = (0x0110, "X-T5")
    private let date = (0x9003, "2026:09:18 14:03:11")
    private let expected = ExifHeader(model: "X-T5", dateTimeOriginal: "2026:09:18 14:03:11")

    private func parse(_ data: Data) -> ExifHeader? { ExifHeader.parse([UInt8](data)) }

    @Test("reads JPEG and TIFF-based RAW in both byte orders", arguments: [true, false])
    func jpegAndTIFF(littleEndian: Bool) {
        let tiff = PhotoBuilder.tiff([model], exif: [date], littleEndian: littleEndian)
        #expect(parse(tiff) == expected)
        #expect(parse(PhotoBuilder.jpeg(tiff)) == expected)
        // JFIF and XMP segments may come first.
        let before = PhotoBuilder.segment(0xE0, Data("JFIF\0".utf8)) + PhotoBuilder.segment(0xE1, Data("http://ns.adobe.com/xap".utf8))
        #expect(parse(PhotoBuilder.jpeg(tiff, before: before)) == expected)
    }

    @Test("reads short text that is stored in the tag itself")
    func inlineText() {
        #expect(parse(PhotoBuilder.tiff([(0x0110, "R5")], exif: [date]))?.model == "R5")
    }

    @Test("reads the preview of a Fuji RAF")
    func raf() {
        var file = Data("FUJIFILMCCD-RAW ".utf8)
        file += Data(count: 84 - file.count) + AtomBuilder.be32(148) + Data(count: 60)
        #expect(parse(file + PhotoBuilder.jpeg(PhotoBuilder.tiff([model], exif: [date]))) == expected)
    }

    @Test("reads the CMT blocks of a Canon CR3")
    func cr3() {
        let blocks = AtomBuilder.box("CMT1", PhotoBuilder.tiff([model])) + AtomBuilder.box("CMT2", PhotoBuilder.tiff([date]))
        let file = AtomBuilder.box("ftyp", Data("crx isom".utf8))
            + AtomBuilder.box("moov", AtomBuilder.box("uuid", Data(count: 16) + blocks))
        #expect(parse(file) == expected)
    }

    @Test("a missing value, another format or a cut-off file yields nil, at any length")
    func incomplete() {
        #expect(parse(PhotoBuilder.jpeg(PhotoBuilder.tiff([model]))) == nil)
        #expect(parse(PhotoBuilder.jpeg(PhotoBuilder.tiff([(0x010F, "Fuji")], exif: [date]))) == nil)
        #expect(parse(Data("not a photo".utf8)) == nil)
        let file = PhotoBuilder.jpeg(PhotoBuilder.tiff([model], exif: [date]))
        for length in 0..<file.count - 1 { #expect(parse(file.prefix(length)) == nil) }
    }

    @Test("random damage never crashes the parser")
    func damaged() {
        var random = SystemRandomNumberGenerator()
        let tiff = PhotoBuilder.tiff([model], exif: [date])
        let cr3 = AtomBuilder.box("ftyp", Data("crx isom".utf8))
            + AtomBuilder.box("moov", AtomBuilder.box("uuid", Data(count: 16) + AtomBuilder.box("CMT1", tiff)))
        for original in [[UInt8](tiff), [UInt8](PhotoBuilder.jpeg(tiff)), [UInt8](cr3)] {
            for _ in 0..<2_000 {
                var bytes = original
                for _ in 0..<3 { bytes[Int.random(in: 0..<bytes.count, using: &random)] = UInt8.random(in: 0...255, using: &random) }
                _ = ExifHeader.parse(bytes)
            }
        }
    }

    @Test("reads a DNG whose date lies far behind the start")
    func dng() throws {
        let directory = try TempDirectory()
        let url = directory.url.appendingPathComponent("a.dng")
        // A long text in the main directory pushes the EXIF directory back.
        let filler = (0x010E, String(repeating: "x", count: 100_000))
        try PhotoBuilder.tiff([filler, model], exif: [date]).write(to: url)
        #expect(ExifHeader.read(url: url) == expected)
    }

    @Test("a photo without a camera model still gets its date through ImageIO")
    func fallback() throws {
        let directory = try TempDirectory()
        let url = directory.url.appendingPathComponent("a.jpg")
        let context = try #require(CGContext(
            data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        let destination = try #require(CGImageDestinationCreateWithURL(url as CFURL, "public.jpeg" as CFString, 1, nil))
        let properties = [kCGImagePropertyExifDictionary: [kCGImagePropertyExifDateTimeOriginal: date.1]]
        CGImageDestinationAddImage(destination, try #require(context.makeImage()), properties as CFDictionary)
        #expect(CGImageDestinationFinalize(destination))

        #expect(ExifHeader.read(url: url) == nil)
        #expect(MetadataExtractor.extract(from: url) == FileMetadata(captureDate: DateParsing.parseExif(date.1)))
    }
}
