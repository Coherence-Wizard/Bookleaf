import CoreGraphics
import Foundation
import Vision

private struct GrayMap {
    let width: Int, height: Int
    var values: [UInt8]
    init?(_ image: CGImage, limit: Double = 460) {
        let scale = min(1, limit / Double(max(image.width, image.height)))
        width = max(1, Int(Double(image.width) * scale))
        height = max(1, Int(Double(image.height) * scale))
        var bytes = [UInt8](repeating: 0, count: width * height)
        let w = width, h = height
        let ok = bytes.withUnsafeMutableBytes { data -> Bool in
            guard let ctx = CGContext(data: data.baseAddress, width: w, height: h, bitsPerComponent: 8,
                bytesPerRow: w, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            ctx.interpolationQuality = .high
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard ok else { return nil }
        values = bytes
    }
    // A colored cover and its tabletop may have almost identical luminance.
    // Measure their RGB separation when the four background corners agree.
    func foregroundMask(_ image: CGImage) -> GrayMap? {
        let w = width, h = height
        guard w >= 16, h >= 16, let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
            bytesPerRow: 4*w, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
            let data = ctx.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        var references: [[Int]] = []
        for (x,y) in [(w/50,h/50),(w-w/50-1,h/50),(w/50,h-h/50-1),(w-w/50-1,h-h/50-1)] {
            var color: [Int] = []
            for c in 0..<3 {
                let samples = (-1...1).flatMap { dy in (-1...1).map { dx in
                    Int(data[4*(min(h-1,max(0,y+dy))*w+min(w-1,max(0,x+dx)))+c])
                } }
                color.append(samples.sorted()[4])
            }
            references.append(color)
        }
        let mean = (0..<3).map { c in references.reduce(0) { $0+$1[c] } / 4 }
        let deviation = references.map { color in (0..<3).map { abs(color[$0]-mean[$0]) }.max()! }.max()!
        guard deviation < 29 else { return nil }
        var result = self
        for i in 0..<w*h {
            let p = data + 4*i
            let difference = max(abs(Int(p[0])-mean[0]),abs(Int(p[1])-mean[1]),abs(Int(p[2])-mean[2]))
            result.values[i] = UInt8(clamping: (difference-deviation-9)*6)
        }
        return result
    }

    func sample(_ x: Double, _ y: Double) -> Double {
        let i = min(width-1, max(0, Int(x * Double(width))))
        let j = min(height-1, max(0, Int(y * Double(height))))
        return Double(values[j * width + i])
    }
}

private struct Line {
    var center: Double
    var slope: Double = 0
    var strength: Double = 0
    func at(_ p: Double) -> Double { center + (p - 0.5) * slope }
}

enum Detector {
    // Fit a line through repeated brightness transitions. Capping each sample
    // stops one patch of text or a specular reflection dominating the score.
    private static func edge(_ map: GrayMap, vertical: Bool, centers: ClosedRange<Double>,
                             along: ClosedRange<Double>, inward: Double, fallback: Double,
                             seam: Bool = false) -> Line {
        var best = Line(center: fallback)
        for center in stride(from: centers.lowerBound, through: centers.upperBound, by: 0.005) {
            for slope in stride(from: -0.36, through: 0.361, by: 0.03) {
                let line = Line(center: center, slope: slope)
                var sum = 0.0
                for i in 0..<29 {
                    let t = along.lowerBound + (along.upperBound - along.lowerBound) * Double(i) / 28
                    let u = line.at(t)
                    if u <= 0 || u >= 1 { continue }
                    func s(_ offset: Double) -> Double {
                        vertical ? map.sample(u + offset, t) : map.sample(t, u + offset)
                    }
                    if seam {
                        let middle = (s(0) * 2 + s(-0.004) + s(0.004)) / 4
                        let left = (s(-0.018) + s(-0.038)) / 2
                        let right = (s(0.018) + s(0.038)) / 2
                        sum += max(-10, min(80, min(left, right) - middle))
                    } else {
                        let inside = (s(inward * 0.007) + s(inward * 0.019)) / 2
                        let outside = (s(-inward * 0.007) + s(-inward * 0.019)) / 2
                        let delta = inside - outside
                        sum += min(85, max(delta, -delta * 0.52))
                    }
                }
                let score = sum / 29 - abs(slope) * 4 - abs(center - fallback) * (seam ? 18 : 10)
                if score > best.strength {
                    best = Line(center: center, slope: slope, strength: score)
                }
            }
        }
        return best.strength >= (seam ? 8 : 12) ? best : Line(center: fallback)
    }

    private static func spine(_ map: GrayMap, vertical: Bool) -> Line {
        edge(map, vertical: vertical, centers: 0.28...0.72, along: 0.19...0.81,
             inward: 0, fallback: 0.5, seam: true)
    }

    static func sidewaysSpine(_ image: CGImage) -> Bool {
        if let map = GrayMap(image) {
            let horizontal = spine(map, vertical: false).strength
            let vertical = spine(map, vertical: true).strength
            if abs(horizontal-vertical) > 10 { return horizontal > vertical }
        }
        return Double(image.height) > Double(image.width)*1.15
    }

    private static func refineMaskEdge(_ map: GrayMap, _ line: Line, vertical: Bool,
                                       along: ClosedRange<Double>, inward: Double) -> Line {
        guard line.strength > 43 else { return line }
        var hits: [(Double, Double)] = []
        for i in 0..<53 {
            let t = along.lowerBound + (along.upperBound-along.lowerBound)*Double(i)/52
            let base = line.at(t)
            func sample(_ u: Double) -> Double { vertical ? map.sample(u,t) : map.sample(t,u) }
            var best: Double?, distance = 1.0
            let step = 1 / Double(vertical ? map.width : map.height)
            for d in stride(from: -0.044, through: 0.044, by: step) {
                let u = base+d
                if sample(u-inward*step) < 126, sample(u+inward*step) >= 126, abs(d) < distance {
                    best = u; distance = abs(d)
                }
            }
            if let best { hits.append((t-0.5,best)) }
        }
        guard hits.count > 36 else { return line }
        let n = Double(hits.count)
        let mx = hits.reduce(0) { $0+$1.0 }/n, my = hits.reduce(0) { $0+$1.1 }/n
        let xx = hits.reduce(0) { $0+($1.0-mx)*($1.0-mx) }
        let xy = hits.reduce(0) { $0+($1.0-mx)*($1.1-my) }
        let slope = xy/xx
        let fit = Line(center: my-mx*slope, slope: slope, strength: line.strength)
        let errors = hits.map { abs($0.1-fit.at($0.0+0.5)) }.sorted()
        return errors[errors.count*3/4] < 0.008 ? fit : line
    }

    private static func cross(_ x: Line, _ y: Line) -> CGPoint {
        let xx = (x.center + x.slope * (y.center - 0.5 - y.slope * 0.5)) / (1 - x.slope * y.slope)
        return CGPoint(x: min(1, max(0, xx)), y: min(1, max(0, y.at(xx))))
    }

    private static func rectangles(_ image: CGImage) -> [Quad] {
        let request = VNDetectRectanglesRequest()
        request.maximumObservations = 12
        request.minimumSize = 0.19
        request.minimumAspectRatio = 0.16
        request.minimumConfidence = 0.5
        request.quadratureTolerance = 38
        try? VNImageRequestHandler(cgImage: image).perform([request])
        return (request.results ?? []).map { r in
            Quad([r.topLeft, r.topRight, r.bottomRight, r.bottomLeft].map { CGPoint(x: $0.x, y: 1-$0.y) })
        }
    }

    // Score the same feature, with the same polarity, along the whole fold.
    // Ink can produce a large local gradient but rarely repeats along one
    // slanted line through all six sections of the book.
    private static func fold(_ image: CGImage, left: Line, right: Line, legacy: Line) -> Line {
        guard let map = GrayMap(image, limit: 960), map.width >= 48, map.height >= 48 else { return legacy }
        let w = map.width, rows = 84, bands = 6
        let lo = Int(max(0.12, left.center + (right.center-left.center)*0.22)*Double(w))
        let hi = Int(min(0.88, right.center - (right.center-left.center)*0.22)*Double(w))
        guard lo < hi else { return legacy }
        let width = Double(w)
        let estimated = (left.center + right.center)/2
        let near = max(2, w/320), far = max(5,w/90)
        var ridge = [Float](repeating: 0, count: rows*w)
        var trough = ridge, step = ridge
        var positions = [Double]()
        for j in 0..<rows {
            let y = 0.23 + 0.54*(Double(j)+0.5)/Double(rows)
            positions.append(y-0.5)
            let row = min(map.height-1, Int(y*Double(map.height)))*w
            let dy = max(1,map.height/350)*w
            func value(_ x: Int) -> Float {
                let k = row+x
                let a = map.values[k-dy], b = map.values[k], c = map.values[k+dy]
                return Float(max(min(a,b), min(max(a,b),c)))
            }
            let smooth = (0..<w).map(value)
            for x in far+1..<w-far-1 {
                let c = smooth[x]
                let l = (smooth[x-near]+smooth[x-far])/2
                let r = (smooth[x+near]+smooth[x+far])/2
                // Keep a narrow highlight, a dark valley, and a sustained
                // light-to-dark page boundary as distinct hypotheses.
                let k = j*w+x
                ridge[k] = min(16, max(-5,c-max(l,r)))
                trough[k] = min(16, max(-5,min(l,r)-c))
                step[k] = min(16,max(-16,(smooth[x+near]-smooth[x-near])*0.75))
            }
        }

        var best = Line(center: estimated)
        let sectionSize = rows/bands
        // Integer offsets let every candidate sample a full sloping line
        // without resampling the image in the inner loop.
        for slopePixels in stride(from: -Int(width*0.36), through: Int(width*0.36), by: 3) {
            let offsets = positions.enumerated().map { $0.offset*w + Int(($0.element*Double(slopePixels)).rounded()) }
            for x in lo...hi {
                var totals = SIMD4<Float>.zero
                var weakest = SIMD4<Float>(repeating: .greatestFiniteMagnitude)
                for band in 0..<bands {
                    var sum = SIMD4<Float>.zero
                    for j in band*sectionSize..<(band+1)*sectionSize {
                        let k = offsets[j]+x
                        let s = step[k]
                        sum += SIMD4(ridge[k], trough[k], s, -s)
                    }
                    totals += sum
                    weakest = pointwiseMin(weakest,sum)
                }
                let scores = totals*(0.76/Float(rows)) + weakest*(0.24/Float(sectionSize))
                let center = Double(x)/width
                let prior = 3*abs(center-estimated) + 0.75*abs(Double(slopePixels)/width)
                let score = Double(scores.max()) - prior
                if score > best.strength {
                    best = Line(center: center, slope: Double(slopePixels)/width, strength: score)
                }
            }
        }
        if best.strength < 3.5 {
            return legacy.strength >= 8 ? legacy : Line(center: estimated)
        }
        return Line(center: best.center, slope: best.slope, strength: best.strength*2)
    }

    // Locate the page-to-background transition immediately beside the fold.
    // This also catches the little V where the pages meet at the top.
    private static func endpoint(_ map: GrayMap, line: Line, near y: Double, inward: Double) -> CGPoint {
        let step = 1/Double(map.height)
        let radius = 0.055
        var bestY = y, bestScore = 0.0
        func strip(_ y: Double) -> Double {
            let x = line.at(y), dx = 1/Double(map.width)
            return (map.sample(x-3*dx,y) + map.sample(x-dx,y) + map.sample(x+dx,y) + map.sample(x+3*dx,y))/4
        }
        let start = max(0, y-radius), end = min(1,y+radius)
        for t in stride(from: start, through: end, by: step) {
            let inside = (strip(t+inward*2*step) + strip(t+inward*4*step))/2
            let outside = (strip(t-inward*2*step) + strip(t-inward*4*step))/2
            let jump = strip(t+inward*step)-strip(t-inward*step)
            let delta = (inside-outside)*0.55+jump*0.45
            let score = max(delta,-delta*0.65) - 240*abs(t-y)
            if score > bestScore { bestScore = score; bestY = t }
        }
        let yy = bestScore >= 18 ? bestY : y
        return CGPoint(x: max(0,min(1,line.at(yy))), y: yy)
    }

    // Trace the paper edge across each page. Search relative to the sloping
    // crop edge so a tilted flat page and a bowed page can be distinguished.
    private static func traceEdge(_ edge: PageEdge, map: GrayMap, outer: CGPoint, inner: CGPoint,
                                pageHeight: Double) -> [(t: Double, lift: Double)] {
        let columns = 39
        let pixel = 1/Double(map.height)
        let radius = max(3, Int(min(0.10, pageHeight*0.15)/pixel))
        let count = 2*radius+1
        var path = [[Int]](), evidence = [[Double]]()
        var previous = [Double](repeating: 0, count: count)
        let dt = 1/Double(columns+1)
        let dx = 1/Double(map.width)
        for col in 0..<columns {
            let t = Double(col+1)*dt
            let x = outer.x + (inner.x-outer.x)*t
            let baseline = outer.y + (inner.y-outer.y)*t
            func strip(_ y: Double) -> Double {
                let a = map.sample(x-dx,y), b = map.sample(x,y), c = map.sample(x+dx,y)
                return max(min(a,b),min(max(a,b),c))
            }
            var parent = [Int](repeating: 0, count: count), scores = previous, contrast = previous
            for k in 0..<count {
                let y = baseline + Double(k-radius)*pixel
                let near = strip(y+pixel)-strip(y-pixel)
                let far = (strip(y+3*pixel)+strip(y+5*pixel)-strip(y-3*pixel)-strip(y-5*pixel))/2
                // A thin ink stroke has paper on both sides. Require a lasting
                // change from background to page, as well as a local edge.
                let gradient = near*far > 0 ? min(abs(near),abs(far)) : 0
                contrast[k] = (0...1).contains(y) ? gradient : 0
                var best = previous[k], from = k
                for j in max(0,k-4)...min(count-1,k+4) {
                    let candidate = previous[j] - Double(abs(k-j))*3
                    if candidate > best { best = candidate; from = j }
                }
                parent[k] = from
                scores[k] = best + min(72,contrast[k]) - 0.36*Double(abs(k-radius))
            }
            previous = scores
            path.append(parent)
            evidence.append(contrast)
        }
        var k = previous.indices.max { previous[$0] < previous[$1] }!
        var offsets = [Int](repeating: radius,count: columns)
        var confident = [Bool](repeating: false,count: columns)
        for col in (0..<columns).reversed() {
            offsets[col] = k
            confident[col] = evidence[col][k] >= 15
            k = path[col][k]
        }
        guard confident.filter({$0}).count >= columns/2 else { return [] }
        var result = [(t: Double, lift: Double)]()
        for col in 1..<(columns-1) where confident[col] {
            if !confident[col-1] && !confident[col+1] { continue }
            let a = offsets[col-1], b = offsets[col], c = offsets[col+1]
            let median = max(min(a,b),min(max(a,b),c))
            result.append((Double(col+1)*dt, edge.outward*Double(median-radius)*pixel))
        }
        return result
    }

    private static func enclose(_ edge: PageEdge, of pages: [Quad], map: GrayMap, spine: Line) -> [Quad] {
        let top = pages[0].points[1], bottom = pages[0].points[2]
        let shared = edge == .top ? top : bottom
        let height = bottom.y-top.y
        guard height > 0.10 else { return pages }
        let outerCorners = edge == .top ? [0,1] : [3,2]
        let outer = pages.indices.map { pages[$0].points[outerCorners[$0]] }
        let contours = outer.map { traceEdge(edge, map: map, outer: $0, inner: shared, pageHeight: height) }
        let pixel = 1/Double(map.height)
        let rise = contours.flatMap { $0 }.map(\.lift).max() ?? 0
        guard rise > 1.5*pixel else { return pages }

        // Choose two straight crop lines which enclose the traced silhouettes.
        // Both must meet on the same extended spine. Minimize the extra area
        // and prefer a small adjustment at the outside corners.
        let limit = min(edge.availableSpace(at: shared.y), height*0.18)
        let first = min(limit,rise)
        var bestCost = Double.infinity, innerLift = 0.0, outerLifts = [0.0,0.0]
        var lift = first
        while true {
            var shifts = [Double]()
            var cost = 0.0
            for i in 0..<2 {
                let required = contours[i].map { sample in
                    (sample.lift + pixel - sample.t*lift)/(1-sample.t)
                }.max() ?? 0
                let shift = min(edge.availableSpace(at: outer[i].y),height*0.14,max(0,required))
                let width = abs(outer[i].x-shared.x)
                cost += width*(lift + 1.35*shift + 15*max(0,required-shift))
                shifts.append(shift)
            }
            if cost < bestCost {
                bestCost = cost; innerLift = lift; outerLifts = shifts
            }
            if lift >= limit { break }
            lift = min(limit,lift+pixel)
        }

        var updated = pages
        let y = shared.y + edge.outward*innerLift
        let endpoint = CGPoint(x: min(1,max(0,spine.at(y))), y: y)
        updated[0].points[edge == .top ? 1 : 2] = endpoint
        updated[1].points[edge == .top ? 0 : 3] = endpoint
        for i in pages.indices {
            let upper = pages[i].points[i], lower = pages[i].points[3-i]
            let slope = (lower.x-upper.x)/max(0.01,lower.y-upper.y)
            let delta = edge.outward*outerLifts[i]
            updated[i].points[outerCorners[i]] = CGPoint(x: min(1,max(0,outer[i].x+delta*slope)), y: outer[i].y+delta)
        }
        return updated.allSatisfy { $0.valid } ? updated : pages
    }

    static func detect(_ image: CGImage, cover: Bool) -> (quads: [Quad], uncertain: Bool, rounded: [Quad]?) {
        let defaults = cover ? [Quad(left: 0, right: 1)] : [Quad(left: 0, right: 0.5), Quad(left: 0.5, right: 1)]
        guard let m = GrayMap(image) else { return (defaults, true, nil) }
        if cover, let mask = m.foregroundMask(image) {
            let l = edge(mask, vertical: true, centers: 0.005...0.42, along: 0.22...0.78, inward: 1, fallback: 0)
            let r = edge(mask, vertical: true, centers: 0.58...0.995, along: 0.22...0.78, inward: -1, fallback: 1)
            let width = r.center-l.center
            let along = (l.center+width*0.15)...(r.center-width*0.15)
            let t = edge(mask, vertical: false, centers: -0.1...0.36, along: along, inward: 1, fallback: 0)
            let b = edge(mask, vertical: false, centers: 0.64...1.1, along: along, inward: -1, fallback: 1)
            let ll = refineMaskEdge(mask,l,vertical: true,along: 0.22...0.78,inward: 1)
            let rr = refineMaskEdge(mask,r,vertical: true,along: 0.22...0.78,inward: -1)
            let tt = refineMaskEdge(mask,t,vertical: false,along: along,inward: 1)
            let bb = refineMaskEdge(mask,b,vertical: false,along: along,inward: -1)
            let cover = Quad([cross(ll,tt),cross(rr,tt),cross(rr,bb),cross(ll,bb)])
            if cover.valid, [l,r,t,b].allSatisfy({ $0.strength > 43 }) { return ([cover],false,nil) }
        }
        let left = edge(m, vertical: true, centers: 0.005...0.28, along: 0.2...0.8, inward: 1, fallback: 0)
        let right = edge(m, vertical: true, centers: 0.72...0.995, along: 0.2...0.8, inward: -1, fallback: 1)
        let mid = cover ? Line(center: 0.5) : fold(image, left: left, right: right, legacy: spine(m, vertical: true))
        let vision = rectangles(image)
        var uncertain = !cover && mid.strength < 8
        var pages: [Quad] = []
        for i in defaults.indices {
            let l = i == 0 ? left : mid, r = cover || i == 1 ? right : mid
            let span = r.center - l.center
            let along = (l.center + span * 0.14)...(r.center - span * 0.14)
            let top = edge(m, vertical: false, centers: -0.1...0.34, along: along, inward: 1, fallback: 0)
            let bottom = edge(m, vertical: false, centers: 0.66...1.1, along: along, inward: -1, fallback: 1)
            let fitted = Quad([cross(l, top), cross(r, top), cross(r, bottom), cross(l, bottom)])
            // A text block inside the page can look perfectly rectangular.
            // Only accept a Vision polygon when it agrees with the expected page footprint.
            let closest = vision.filter { $0.valid }.map { q -> (Quad, Double) in
                let distances = zip(q.points, fitted.points).map { hypot($0.x - $1.x, $0.y - $1.y) }
                return (q, distances.max() ?? 1)
            }.min { $0.1 < $1.1 }
            if let closest, closest.1 < (cover ? 0.15 : 0.095) {
                pages.append(closest.0)
            } else if fitted.valid {
                pages.append(fitted)
                if [l,r,top,bottom].contains(where: { $0.strength < 12 }) { uncertain = true }
            } else {
                pages.append(defaults[i])
                uncertain = true
            }
        }
        if !cover {
            let topY = (pages[0].points[1].y + pages[1].points[0].y)/2
            let bottomY = (pages[0].points[2].y + pages[1].points[3].y)/2
            let top = endpoint(m, line: mid, near: topY, inward: 1)
            let bottom = endpoint(m, line: mid, near: bottomY, inward: -1)
            var joined = pages
            joined[0].points[1] = top
            joined[1].points[0] = top
            joined[0].points[2] = bottom
            joined[1].points[3] = bottom
            if joined.allSatisfy({ $0.valid }) {
                var rounded = enclose(.top, of: joined, map: m, spine: mid)
                let lower = enclose(.bottom, of: joined, map: m, spine: mid)
                for page in joined.indices {
                    for corner in PageEdge.bottom.corners { rounded[page].points[corner] = lower[page].points[corner] }
                }
                return (joined, uncertain, rounded.allSatisfy { $0.valid } ? rounded : joined)
            }
            else { pages = defaults; uncertain = true }
        }
        return (pages, uncertain, nil)
    }
}
