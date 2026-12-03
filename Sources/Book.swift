import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

enum BookError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self { case .message(let text): return text }
    }
}

struct Quad: Equatable {
    // Clockwise in display coordinates, with the origin at the top left.
    var points: [CGPoint]
    init(_ points: [CGPoint]) { precondition(points.count == 4); self.points = points }
    init(left: Double, right: Double) {
        points = [CGPoint(x: left, y: 0), CGPoint(x: right, y: 0),
                  CGPoint(x: right, y: 1), CGPoint(x: left, y: 1)]
    }
    var valid: Bool {
        for i in 0..<4 {
            let a = points[i], b = points[(i + 1) % 4], c = points[(i + 2) % 4]
            if (b.x-a.x)*(c.y-b.y) - (b.y-a.y)*(c.x-b.x) < 0.002 { return false }
        }
        return true
    }

    static func movingCorner(in quads: [Quad], page: Int, corner: Int, to point: CGPoint) -> [Quad] {
        var updated = quads
        updated[page].points[corner] = point
        if quads.count == 2 {
            switch (page,corner) {
            case (0,1): updated[1].points[0] = point
            case (0,2): updated[1].points[3] = point
            case (1,0): updated[0].points[1] = point
            case (1,3): updated[0].points[2] = point
            default: break
            }
        }
        return updated.allSatisfy { $0.valid } ? updated : quads
    }
}

enum PageEdge {
    case top, bottom

    var corners: Range<Int> { self == .top ? 0..<2 : 2..<4 }
    var outward: Double { self == .top ? -1 : 1 }
    func availableSpace(at y: CGFloat) -> CGFloat { self == .top ? y : 1-y }
}

enum Finish: String, CaseIterable, Identifiable {
    case paper = "Clean Paper", color = "Original Color", gray = "Grayscale"
    var id: Self { self }
}

struct PhotoInfo {
    let url: URL
    let date: Date
    let dateSource: String
    var hasCaptureDate: Bool { dateSource == "Capture time" }
}

struct Shot: Identifiable {
    var id: URL { info.url }
    var info: PhotoInfo
    var thumbnail: CGImage
    var corners: [Quad]
    var detected: [Quad]
    var finish: Finish
    var sharpen = false
    var turn: PageTurn = .upright
    var checkOrientation = false
    var needsReview: Bool
    var roundedDetection: [Quad]?
    var includesRoundedEdges = false
    var alternateCrop: [Quad]?
    var resetCrop: [Quad] { includesRoundedEdges ? (roundedDetection ?? detected) : detected }

    mutating func setRoundedEdges(_ enabled: Bool) {
        guard corners.count == 2, includesRoundedEdges != enabled else { return }
        var next = corners
        if let saved = alternateCrop {
            next = saved
        } else if let rounded = roundedDetection {
            for page in corners.indices {
                for corner in corners[page].points.indices {
                    let old = detected[page].points[corner], new = rounded[page].points[corner]
                    let current = corners[page].points[corner]
                    next[page].points[corner] = CGPoint(x: min(1,max(0,current.x+(new.x-old.x))),
                                                        y: min(1,max(0,current.y+(new.y-old.y))))
                }
            }
            if !next.allSatisfy({ $0.valid }) { next = rounded }
        }
        alternateCrop = corners
        corners = next
        includesRoundedEdges = enabled
    }

    static func analyze(_ info: PhotoInfo, cover: Bool, previous: PageTurn? = nil,
                        manualTurn: PageTurn? = nil) throws -> Shot {
        let image = try Photos.image(info.url, limit: 1600)
        let assessment = try manualTurn.map { (turn: $0, uncertain: false) }
            ?? PageTurn.assess(image, cover: cover, preceding: previous)
        let upright = try assessment.turn.apply(to: image)
        let detection = Detector.detect(upright, cover: cover)
        let thumbnail = try Photos.image(info.url, limit: 144, turn: assessment.turn)
        return Shot(info: info, thumbnail: thumbnail, corners: detection.quads, detected: detection.quads,
                    finish: cover ? .color : .paper, turn: assessment.turn, checkOrientation: assessment.uncertain,
                    needsReview: detection.uncertain, roundedDetection: detection.rounded)
    }
}

enum Photos {
    static let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey,
                                             .creationDateKey, .contentModificationDateKey]
    static func inputs(_ urls: [URL]) throws -> [PhotoInfo] {
        var files = Set<URL>()
        for url in urls {
            let isFolder = try url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true
            let entries = isFolder ? try FileManager.default.contentsOfDirectory(at: url,
                includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles]) : [url]
            for entry in entries {
                let values = try entry.resourceValues(forKeys: keys)
                let ext = entry.pathExtension.lowercased()
                let common: Set<String> = ["jpg","jpeg","jpe","png","heic","heif","tif","tiff","webp","avif","bmp","gif","dng"]
                if values.isRegularFile == true, common.contains(ext) || UTType(filenameExtension: ext)?.conforms(to: .image) == true {
                    files.insert(entry.standardizedFileURL)
                }
            }
        }
        if files.isEmpty { throw BookError.message("No photos were found. Choose image files or a folder containing them.") }
        // Parse a camera's local time consistently when it supplies no time zone.
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy:MM:dd HH:mm:ss"
        let zoned = DateFormatter()
        zoned.locale = formatter.locale
        zoned.calendar = formatter.calendar
        zoned.dateFormat = "yyyy:MM:dd HH:mm:ssXXXXX"
        var result: [PhotoInfo] = []
        for url in files {
            try Task.checkCancellation()
            let (src, index) = try source(url)
            let props = CGImageSourceCopyPropertiesAtIndex(src, index, nil) as? [String: Any]
            let exif = props?[kCGImagePropertyExifDictionary as String] as? [String: Any]
            let tiff = props?[kCGImagePropertyTIFFDictionary as String] as? [String: Any]
            let original = exif?[kCGImagePropertyExifDateTimeOriginal as String] as? String
            let digitized = exif?[kCGImagePropertyExifDateTimeDigitized as String] as? String
            let raw = original ?? digitized ?? tiff?[kCGImagePropertyTIFFDateTime as String] as? String
            let offsetKey = original != nil ? kCGImagePropertyExifOffsetTimeOriginal : kCGImagePropertyExifOffsetTimeDigitized
            let offset = exif?[offsetKey as String] as? String
            if let raw, var date = (offset.flatMap { zoned.date(from: raw + $0) } ?? formatter.date(from: raw)) {
                let subKey = original != nil ? kCGImagePropertyExifSubsecTimeOriginal : kCGImagePropertyExifSubsecTimeDigitized
                if let fraction = exif?[subKey as String] as? String,
                   let sub = Double("0." + fraction.trimmingCharacters(in: .whitespaces)), sub < 1 {
                    date.addTimeInterval(sub)
                }
                let label = original != nil ? "Capture time" : (digitized != nil ? "Digitized time" : "Image timestamp")
                result.append(PhotoInfo(url: url, date: date, dateSource: label))
            } else {
                let v = try url.resourceValues(forKeys: keys)
                guard let date = v.creationDate ?? v.contentModificationDate else {
                    throw BookError.message("Could not date \(url.lastPathComponent).")
                }
                result.append(PhotoInfo(url: url, date: date, dateSource: v.creationDate != nil ? "File creation time" : "File modification time"))
            }
        }
        return result.sorted {
            if $0.date != $1.date { return $0.date < $1.date }
            let cmp = $0.url.lastPathComponent.localizedStandardCompare($1.url.lastPathComponent)
            return cmp == .orderedSame ? $0.url.path < $1.url.path : cmp == .orderedAscending
        }
    }

    static func source(_ url: URL) throws -> (CGImageSource, Int) {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetCount(source) > 0 else {
            throw BookError.message("Could not open \(url.lastPathComponent). Check that the photo is readable.")
        }
        return (source, CGImageSourceGetPrimaryImageIndex(source))
    }

    static func image(_ url: URL, limit: Int, turn: PageTurn = .upright) throws -> CGImage {
        let (source, index) = try source(url)
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: limit,
            kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceShouldCacheImmediately: true
        ]
        guard let img = CGImageSourceCreateThumbnailAtIndex(source, index, options as CFDictionary) else {
            throw BookError.message("Could not decode \(url.lastPathComponent).")
        }
        return try turn.apply(to: img)
    }
}
