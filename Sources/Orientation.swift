import CoreGraphics
import Foundation
import ImageIO
import Vision

// The additional turn is relative to Image I/O's EXIF-normalized pixels.
enum PageTurn: Int, CaseIterable {
    case upright, clockwise, inverted, counterclockwise

    func adding(_ quarterTurns: Int) -> PageTurn {
        PageTurn(rawValue: (rawValue + quarterTurns + 4) % 4)!
    }

    func apply(to image: CGImage) throws -> CGImage {
        guard self != .upright else { return image }
        let swap = self != .inverted
        let width = swap ? image.height : image.width, height = swap ? image.width : image.height
        guard let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: 0, space: Processor.space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { throw BookError.message("Could not allocate space to rotate this photo.") }
        ctx.translateBy(x: CGFloat(width)/2, y: CGFloat(height)/2)
        ctx.rotate(by: -CGFloat(rawValue) * .pi/2)
        ctx.interpolationQuality = .none
        let w = CGFloat(image.width), h = CGFloat(image.height)
        ctx.draw(image, in: CGRect(x: -w/2, y: -h/2, width: w, height: h))
        guard let rotated = ctx.makeImage() else { throw BookError.message("Could not rotate this photo.") }
        return rotated
    }

    private static func readingDirection(_ image: CGImage) -> PageTurn? {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.automaticallyDetectsLanguage = true
        request.usesLanguageCorrection = false
        request.minimumTextHeight = 0.008
        do { try VNImageRequestHandler(cgImage: image).perform([request]) }
        catch { return nil }

        // Accurate recognition reports each line's corners in reading orientation.
        // Its top edge points right when upright and up for a counterclockwise photo.
        var votes = [Double](repeating: 0, count: allCases.count)
        for line in request.results ?? [] {
            guard let text = line.topCandidates(1).first, text.confidence >= 0.55 else { continue }
            let letters = text.string.filter { $0.isLetter || $0.isNumber }.count
            guard letters >= 2 else { continue }
            let dx = (line.topRight.x-line.topLeft.x) * CGFloat(image.width)
            let dy = (line.topRight.y-line.topLeft.y) * CGFloat(image.height)
            let major = max(abs(dx),abs(dy)), minor = min(abs(dx),abs(dy))
            guard major > 0, minor < major * 0.7 else { continue }
            let turn: PageTurn
            if abs(dx) > abs(dy) { turn = dx > 0 ? .upright : .inverted }
            else { turn = dy > 0 ? .clockwise : .counterclockwise }
            votes[turn.rawValue] += Double(min(letters,32)) * Double(text.confidence)
        }
        let best = allCases.max { votes[$0.rawValue] < votes[$1.rawValue] }!
        let weight = votes[best.rawValue]
        return weight >= 3 && weight >= votes.reduce(0,+)*0.68 ? best : nil
    }

    static func assess(_ image: CGImage, cover: Bool, preceding: PageTurn?) throws -> (turn: PageTurn, uncertain: Bool) {
        try Task.checkCancellation()
        let direction = autoreleasepool { readingDirection(image) }
        try Task.checkCancellation()
        if let direction { return (direction, false) }
        guard !cover else { return (.upright, true) }
        // A spine can identify the page axis but gives no evidence of which
        // end is the top. Prefer the nearby spread's reading direction on ties.
        let sideways = Detector.sidewaysSpine(image)
        let candidates: [PageTurn] = sideways ? [.clockwise, .counterclockwise] : [.upright, .inverted]
        if let preceding, candidates.contains(preceding) { return (preceding, true) }
        return (candidates[0], true)
    }
}
