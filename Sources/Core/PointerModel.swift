import Foundation
import CoreGraphics

struct PointerCalibration: Sendable, Equatable {
    var screen: CGSize        // points
    var home: CGPoint         // where `home` leaves the pointer
    var homeDown: CGPoint     // where `home down` leaves it
    var gainX: Double         // points per mouse unit at `speed`
    var gainY: Double
    /// Mouse units per report. iOS accelerates the pointer by report size, so the gains hold at this one speed only.
    static let speed = 9
}

enum PointerMath {
    struct Probe: Sendable, Equatable { let fromHomeDown: Bool; let dx: Int; let dy: Int; let landed: CGPoint }

    static func fit(_ probes: [Probe], screen: CGSize) -> PointerCalibration? {
        let fromHome = probes.filter { !$0.fromHomeDown }, fromHomeDown = probes.filter(\.fromHomeDown)
        guard Set(fromHome.map(\.dx)).count >= 2, Set(fromHome.map(\.dy)).count >= 2, !fromHomeDown.isEmpty else { return nil }
        // Both corners lie on the left edge, so x has one offset; in y each corner has its own.
        let x = leastSquaresLines([probes.map { Sample(units: Double($0.dx), points: $0.landed.x) }])
        let y = leastSquaresLines([fromHome, fromHomeDown].map { $0.map { Sample(units: Double($0.dy), points: $0.landed.y) } })
        let fitted = PointerCalibration(screen: screen, home: CGPoint(x: x.offsets[0], y: y.offsets[0]),
                                        homeDown: CGPoint(x: x.offsets[0], y: y.offsets[1]), gainX: x.slope, gainY: y.slope)
        let explainsEveryProbe = probes.allSatisfy {
            distance(landing(fromHomeDown: $0.fromHomeDown, dx: $0.dx, dy: $0.dy, fitted), $0.landed) <= largestResidual
        }
        return isPlausible(fitted) && explainsEveryProbe ? fitted : nil
    }

    struct Approach: Sendable, Equatable { let fromHomeDown: Bool; let dx: Int; let dy: Int; let lands: CGPoint }

    /// Starts at the corner vertically nearer to the target: the gain is a few percent off from run to run, so the shorter
    /// run lands closer.
    static func approach(to target: CGPoint, _ c: PointerCalibration) -> Approach {
        let fromHomeDown = abs(target.y - c.homeDown.y) < abs(target.y - c.home.y)
        let corner = fromHomeDown ? c.homeDown : c.home
        // The pointer rests against the corner's edges; units pushed into them are not travelled.
        let dx = max(0, units(across: target.x - corner.x, gain: c.gainX))
        let vertical = units(across: target.y - corner.y, gain: c.gainY)
        let dy = fromHomeDown ? min(0, vertical) : max(0, vertical)
        return Approach(fromHomeDown: fromHomeDown, dx: dx, dy: dy, lands: landing(fromHomeDown: fromHomeDown, dx: dx, dy: dy, c))
    }

    static func correction(from: CGPoint, to: CGPoint, _ c: PointerCalibration) -> (dx: Int, dy: Int) {
        (units(across: to.x - from.x, gain: c.gainX), units(across: to.y - from.y, gain: c.gainY))
    }

    static func pointerShift(before: ProbeLogic.Grid, after: ProbeLogic.Grid, expectedStart: CGPoint, expectedEnd: CGPoint,
                             radius: CGSize) -> (start: CGPoint, end: CGPoint)? {
        let (columns, rows) = (before.width, before.height)
        let (cells, overflows) = columns.multipliedReportingOverflow(by: rows)
        guard columns > 0, rows > 0, !overflows, after.width == columns, after.height == rows,
              before.gray.count == cells, after.gray.count == cells else { return nil }
        let startWindow = Window(around: expectedStart, radius: radius, columns: columns, rows: rows)
        let endWindow = Window(around: expectedEnd, radius: radius, columns: columns, rows: rows)
        // Cells outside the windows are dropped before blobs are grown, so that motion elsewhere on the screen can
        // neither be picked nor merge with the pointer.
        var candidates = changes(before, after, windows: [startWindow, endWindow]).filter(\.isPointerSized)
        guard let nearStart = nearest(candidates, to: startWindow.centre) else { return nil }
        let start = candidates.remove(at: nearStart)
        guard let nearEnd = nearest(candidates, to: endWindow.centre) else { return nil }
        let end = candidates[nearEnd]
        let measured = CGVector(dx: end.centre.x - start.centre.x, dy: end.centre.y - start.centre.y)
        let expected = CGVector(dx: endWindow.centre.x - startWindow.centre.x, dy: endWindow.centre.y - startWindow.centre.y)
        guard startWindow.contains(start.centre), endWindow.contains(end.centre), isExpectedMove(measured, expected) else { return nil }
        func fraction(_ spot: CGPoint) -> CGPoint { CGPoint(x: spot.x / Double(columns), y: spot.y / Double(rows)) }
        return (fraction(start.centre), fraction(end.centre))
    }

    /// Cells in the smallest patch of change that counts as a mark; fewer are reader noise.
    static let smallestMark = 4

    /// The largest patch of cells that changed between two frames around a spot (in cells; 0 when nothing did).
    /// A pointer at rest with nothing moving at it leaves none. nil when the frames cannot be compared.
    static func largestChange(around spot: CGPoint, before: ProbeLogic.Grid, after: ProbeLogic.Grid, radius: CGSize) -> Int? {
        let (columns, rows) = (before.width, before.height)
        let (cells, overflows) = columns.multipliedReportingOverflow(by: rows)
        guard columns > 0, rows > 0, !overflows, after.width == columns, after.height == rows,
              before.gray.count == cells, after.gray.count == cells else { return nil }
        let window = Window(around: spot, radius: radius, columns: columns, rows: rows)
        return changes(before, after, windows: [window]).lazy.map(\.cells).max() ?? 0
    }
}

// MARK: The model

extension PointerMath {
    static func isPlausible(_ c: PointerCalibration) -> Bool {
        let width = Double(c.screen.width), height = Double(c.screen.height)
        guard width > 0, height > 0, width.isFinite, height.isFinite else { return false }
        // Points per unit; 0.78 was measured on the test device.
        let gain = 0.2...3.0
        // The display's rounded corner holds the pointer in from the left edge: 47 of 390 pt measured.
        let cornerX = 0...0.25 * width
        // The fit runs the probes back to zero units, so noise may put a corner up to 8 pt outside the screen; one that
        // is more than a tenth of the height inside it is not a corner.
        let homeY = -8...0.1 * height, homeDownY = 0.9 * height...height + 8
        return gain.contains(c.gainX) && gain.contains(c.gainY) && cornerX.contains(Double(c.home.x))
            && homeY.contains(Double(c.home.y)) && homeDownY.contains(Double(c.homeDown.y))
    }
}

private extension PointerMath {
    /// Points a probe may land from where the fit puts it. Scatter between runs is 10-15 pt; past 20 a probe did not
    /// move the way the model assumes.
    static let largestResidual = 20.0
    /// Reports in the longest move ever asked for: 90 000 units, over twenty screen heights even at the lowest plausible gain.
    static let reportLimit = 10_000.0

    static func landing(fromHomeDown: Bool, dx: Int, dy: Int, _ c: PointerCalibration) -> CGPoint {
        let corner = fromHomeDown ? c.homeDown : c.home
        return CGPoint(x: corner.x + c.gainX * Double(dx), y: corner.y + c.gainY * Double(dy))
    }

    /// Units for a distance in points, in whole reports: a shorter last report would be a slower one, and the gain
    /// holds at `speed` only.
    static func units(across points: Double, gain: Double) -> Int {
        let reports = (points / gain / Double(PointerCalibration.speed)).rounded()
        // Beyond the limit the distance is not a real one (zero gain, a point that is not a number). It becomes no move
        // at all, where converting it to Int would trap in the middle of a plan.
        guard reports.magnitude <= reportLimit else { return 0 }
        return Int(reports) * PointerCalibration.speed
    }

    struct Sample { let units: Double; let points: Double }

    /// One line per group, all with the same slope: the gain belongs to the pointer, the offset to the corner a group
    /// of probes started from.
    static func leastSquaresLines(_ groups: [[Sample]]) -> (slope: Double, offsets: [Double]) {
        let means = groups.map { group in
            Sample(units: group.map(\.units).reduce(0, +) / Double(group.count),
                   points: group.map(\.points).reduce(0, +) / Double(group.count))
        }
        var spread = 0.0, covariance = 0.0
        for (group, mean) in zip(groups, means) {
            for sample in group {
                spread += (sample.units - mean.units) * (sample.units - mean.units)
                covariance += (sample.units - mean.units) * (sample.points - mean.points)
            }
        }
        let slope = covariance / spread
        return (slope, means.map { $0.points - slope * $0.units })
    }

    static func distance(_ a: CGPoint, _ b: CGPoint) -> Double { hypot(a.x - b.x, a.y - b.y) }
}

// MARK: The pointer in the difference of two frames

private extension PointerMath {
    /// Gray levels (of 255) a cell must differ by between the frames to count as changed.
    static let changedGrayLevels = 16
    /// Cells the two blobs must be apart to be one pointer before and after a move.
    static let shortestShift = 2.0
    /// cos 60°: the widest angle between the measured and the expected direction of the move.
    static let widestTurn = 0.5

    /// A rectangle around where the pointer is expected, in cell units (a cell's centre is its index + 0.5). On a grid
    /// with the screen's proportions cells are square and screen fractions are not, so distances and angles are taken here.
    struct Window {
        let centre: CGPoint
        let half: CGSize

        init(around expected: CGPoint, radius: CGSize, columns: Int, rows: Int) {
            centre = CGPoint(x: expected.x * Double(columns), y: expected.y * Double(rows))
            half = CGSize(width: radius.width * Double(columns), height: radius.height * Double(rows))
        }

        func contains(_ spot: CGPoint) -> Bool {
            abs(spot.x - centre.x) <= half.width && abs(spot.y - centre.y) <= half.height
        }

        // Test the axes separately using the original cell-centre predicate, including boundary ties.
        func spans(columns: Int, rows: Int) -> (x: Range<Int>, y: Range<Int>) {
            func span(_ count: Int, _ centre: CGFloat, _ half: CGFloat) -> Range<Int> {
                let indices = 0..<count
                guard let first = indices.first(where: { abs(Double($0) + 0.5 - centre) <= half }),
                      let last = indices.last(where: { abs(Double($0) + 0.5 - centre) <= half }) else { return 0..<0 }
                return first..<(last + 1)
            }
            return (span(columns, centre.x, half.width), span(rows, centre.y, half.height))
        }
    }

    struct Blob {
        private(set) var cells = 1
        private var sumX: Int, sumY: Int, columns: ClosedRange<Int>, rows: ClosedRange<Int>

        init(x: Int, y: Int) { sumX = x; sumY = y; columns = x...x; rows = y...y }

        mutating func add(x: Int, y: Int) {
            cells += 1; sumX += x; sumY += y
            columns = min(columns.lowerBound, x)...max(columns.upperBound, x)
            rows = min(rows.lowerBound, y)...max(rows.upperBound, y)
        }

        var centre: CGPoint { CGPoint(x: Double(sumX) / Double(cells) + 0.5, y: Double(sumY) / Double(cells) + 0.5) }

        /// What the pointer leaves where it was and where it is now: its dot is about 6 cells across on a 96-column
        /// grid. Smaller blobs are noise, larger ones are content that changed.
        var isPointerSized: Bool { (smallestMark...120).contains(cells) && (2...16).contains(columns.count) && (2...16).contains(rows.count) }
    }

    /// 8-connected groups of watched cells, in row order of their first cell so that equal frames give equal picks.
    static func changes(_ before: ProbeLogic.Grid, _ after: ProbeLogic.Grid, windows: [Window]) -> [Blob] {
        let columns = before.width, rows = before.height
        let spans = windows.map { $0.spans(columns: columns, rows: rows) }.sorted { $0.x.lowerBound < $1.x.lowerBound }
        var open = [Bool](repeating: false, count: before.gray.count)
        var seeds: [Int] = []
        // Merge overlapping windows per row. Never bridge separate windows through unrelated motion.
        for y in 0..<rows {
            var visited = 0
            for span in spans where span.y.contains(y) && span.x.upperBound > visited {
                let offset = y * columns
                for i in (offset + max(visited, span.x.lowerBound))..<(offset + span.x.upperBound)
                    where abs(Int(before.gray[i]) - Int(after.gray[i])) >= changedGrayLevels {
                    open[i] = true
                    seeds.append(i)
                }
                visited = span.x.upperBound
            }
        }
        var found: [Blob] = []
        for seed in seeds where open[seed] {
            open[seed] = false
            var blob = Blob(x: seed % columns, y: seed / columns), frontier = [seed]
            while let cell = frontier.popLast() {
                let (x, y) = (cell % columns, cell / columns)
                for ny in max(0, y - 1)...min(rows - 1, y + 1) {
                    for nx in max(0, x - 1)...min(columns - 1, x + 1) where open[ny * columns + nx] {
                        open[ny * columns + nx] = false
                        blob.add(x: nx, y: ny)
                        frontier.append(ny * columns + nx)
                    }
                }
            }
            found.append(blob)
        }
        return found
    }

    static func nearest(_ blobs: [Blob], to spot: CGPoint) -> Int? {
        blobs.indices.min { distance(blobs[$0].centre, spot) < distance(blobs[$1].centre, spot) }
    }

    static func isExpectedMove(_ measured: CGVector, _ expected: CGVector) -> Bool {
        let travelled = hypot(measured.dx, measured.dy), wanted = hypot(expected.dx, expected.dy)
        guard travelled >= shortestShift, wanted > 0 else { return false }
        return measured.dx * expected.dx + measured.dy * expected.dy >= widestTurn * travelled * wanted
    }
}
