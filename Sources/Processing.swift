import Foundation
import CoreGraphics
import CoreImage
import ImageIO
import UniformTypeIdentifiers
import Darwin

enum Processor {
    static let space = CGColorSpace(name: CGColorSpace.sRGB)!
    static let context = CIContext(options: [.cacheIntermediates: false, .workingColorSpace: space])
    static func render(_ photo: CGImage, quad: Quad, finish: Finish, sharpen: Bool = false) throws -> CGImage {
        let input = CIImage(cgImage: photo)
        let keys = ["inputTopLeft", "inputTopRight", "inputBottomRight", "inputBottomLeft"]
        var args: [String: Any] = [:]
        for (key, p) in zip(keys, quad.points) {
            args[key] = CIVector(x: p.x * input.extent.width, y: (1-p.y) * input.extent.height)
        }
        var corrected = input.applyingFilter("CIPerspectiveCorrection", parameters: args)
        let bounds = corrected.extent.integral
        guard quad.valid, bounds.width.isFinite, bounds.height.isFinite, bounds.width >= 2, bounds.height >= 2 else {
            throw BookError.message("Could not straighten this page. Move its corners farther apart and try again.")
        }
        if sharpen {
            // Scale the neighborhood with the page so preview and export
            // emphasize strokes at the same physical size.
            let radius = min(3, max(0.75, max(bounds.width,bounds.height)/1000))
            corrected = corrected.clampedToExtent()
                .applyingFilter("CIUnsharpMask", parameters: [kCIInputRadiusKey: radius, kCIInputIntensityKey: 0.85])
                .cropped(to: corrected.extent)
        }
        guard let image = context.createCGImage(corrected, from: bounds, format: .RGBA8, colorSpace: space) else {
            throw BookError.message("Could not render the processed page.")
        }
        return finish == .color ? image : try clean(image, grayscale: finish == .gray)
    }

    private static func clean(_ image: CGImage, grayscale: Bool) throws -> CGImage {
        let w = image.width, h = image.height
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
            space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),
            let data = ctx.data?.assumingMemoryBound(to: UInt8.self) else { throw BookError.message("Insufficient memory to clean the page.") }
        ctx.setFillColor(gray: 1, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        // Estimate the paper level per tile at its 85th percentile. Bilinear
        // interpolation avoids tile borders and lifts broad shadows gradually.
        let tile = max(12, min(w,h) / 12)
        let nx = (w + tile - 1) / tile, ny = (h + tile - 1) / tile
        var gains = [Double](repeating: 1, count: nx * ny)
        for gy in 0..<ny {
            for gx in 0..<nx {
                var bins = [Int](repeating: 0, count: 256)
                var count = 0
                let step = max(tile / 32, 1)
                for y in stride(from: gy*tile, to: min(h, (gy+1)*tile), by: step) {
                    for x in stride(from: gx*tile, to: min(w, (gx+1)*tile), by: step) {
                        let p = data + 4*(y*w+x)
                        bins[(77*Int(p[0]) + 150*Int(p[1]) + 29*Int(p[2])) >> 8] += 1
                        count += 1
                    }
                }
                var n = 0, level = 255
                for i in 0..<256 {
                    n += bins[i]
                    if n * 100 >= count * 85 { level = i; break }
                }
                gains[gy*nx+gx] = min(1.55, 249 / Double(max(1,level)))
            }
        }
        // Average low-chroma paper samples to correct mild lighting casts.
        var paper = [Double](repeating: 0, count: 3)
        if !grayscale {
            let step = max(1, min(w, h) / 100)
            for y in stride(from: 0, to: h, by: step) {
                for x in stride(from: 0, to: w, by: step) {
                    let p = data + 4*(y*w+x)
                    let low = min(p[0],p[1],p[2]), high = max(p[0],p[1],p[2])
                    if low > 115, high-low < 58 {
                        for c in 0..<3 { paper[c] += Double(p[c]) }
                    }
                }
            }
        }
        let neutral = (77*paper[0] + 150*paper[1] + 29*paper[2])/256
        let balance = paper.map { $0 > 0 ? min(1.16, max(0.9, neutral/$0)) : 1 }
        let xs = (0..<w).map { x -> (Int, Int, Double) in
            let t = min(Double(nx-1), max(0, (Double(x)+0.5)/Double(tile)-0.5))
            return (Int(t), min(nx-1, Int(t)+1), t-floor(t))
        }
        for y in 0..<h {
            if y % 128 == 0 { try Task.checkCancellation() }
            let t = min(Double(ny-1), max(0, (Double(y)+0.5)/Double(tile)-0.5))
            let a = Int(t)*nx, b = min(ny-1, Int(t)+1)*nx, frac = t-floor(t)
            let row = (0..<nx).map { gains[a+$0] + (gains[b+$0]-gains[a+$0])*frac }
            for x in 0..<w {
                let (i,j,f) = xs[x]
                let gain = (row[i] + (row[j]-row[i])*f) * 1.06
                let p = data + 4*(y*w+x)
                if grayscale {
                    let lum = (77*Int(p[0]) + 150*Int(p[1]) + 29*Int(p[2])) >> 8
                    let v = UInt8(clamping: Int((Double(lum)-9)*gain))
                    p[0] = v; p[1] = v; p[2] = v
                } else {
                    for c in 0..<3 { p[c] = UInt8(clamping: Int((Double(p[c])*balance[c]-9)*gain)) }
                }
            }
        }
        guard let result = ctx.makeImage() else { throw BookError.message("Could not finish page cleanup.") }
        return result
    }

    // JPEG-backed images keep multipage scans practical to store and share.
    static func compressed(_ image: CGImage) throws -> CGImage {
        let bytes = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(bytes, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw BookError.message("Could not start PDF image encoding.")
        }
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: 0.92] as CFDictionary)
        guard CGImageDestinationFinalize(dest), let provider = CGDataProvider(data: bytes as CFData),
              let jpg = CGImage(jpegDataProviderSource: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
        else { throw BookError.message("Could not encode a PDF page.") }
        return jpg
    }

    static func export(_ shots: [Shot], to url: URL, progress: (Int, Int) -> Void) throws {
        guard !shots.isEmpty else { throw BookError.message("Choose book photos before exporting.") }
        let tmp = url.deletingLastPathComponent().appendingPathComponent(".bookleaf-\(UUID().uuidString).pdf")
        defer { try? FileManager.default.removeItem(at: tmp) }
        guard let document = CGContext(tmp as CFURL, mediaBox: nil, [
            kCGPDFContextCreator: "Bookleaf", kCGPDFContextTitle: url.deletingPathExtension().lastPathComponent
        ] as CFDictionary) else { throw BookError.message("Could not create the PDF in that folder.") }
        var closed = false
        defer { if !closed { document.closePDF() } }
        let total = shots.reduce(0) { $0 + $1.corners.count }
        var count = 0
        for shot in shots {
            try Task.checkCancellation()
            try autoreleasepool {
                let image = try Photos.image(shot.id, limit: 6000, turn: shot.turn)
                for quad in shot.corners {
                    try Task.checkCancellation()
                    try autoreleasepool {
                        let page = try compressed(render(image, quad: quad, finish: shot.finish, sharpen: shot.sharpen))
                        var box = CGRect(x: 0, y: 0, width: Double(page.width)*72/300, height: Double(page.height)*72/300)
                        let media = Data(bytes: &box, count: MemoryLayout<CGRect>.size)
                        document.beginPDFPage([kCGPDFContextMediaBox: media] as CFDictionary)
                        document.draw(page, in: box)
                        document.endPDFPage()
                    }
                    count += 1
                    progress(count,total)
                }
            }
        }
        document.closePDF()
        closed = true
        try Task.checkCancellation()
        guard let pdf = CGPDFDocument(tmp as CFURL), pdf.numberOfPages == total else {
            throw BookError.message("The PDF did not pass its page count check. Check the available disk space and try again.")
        }
        if Darwin.rename(tmp.path, url.path) != 0 { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }
}
