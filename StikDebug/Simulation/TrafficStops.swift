import CoreLocation

// MARK: - Traffic lights and stop signs along a route
//
// Real traffic signals and stop signs come from OpenStreetMap (fetched together
// with the speed limits in RoutePlayer). Each one is projected onto the route so
// the player knows at which odometer distance it sits. When the route is
// prepared, every light is randomly red or green; a red light or a stop sign
// makes the car brake smoothly, wait, and pull away again.

enum TrafficControlKind {
    case signal
    case stopSign
}

struct TrafficControlNode {
    let coordinate: CLLocationCoordinate2D
    let kind: TrafficControlKind
}

struct TrafficStop {
    /// Distance from the route start (metres) where the car stops.
    let odometer: CLLocationDistance
    let kind: TrafficControlKind
    /// Whether the car has to stop here this time (red light / stop sign).
    var willStop: Bool
    /// How long the car waits once stopped (seconds).
    var wait: TimeInterval
    /// Already passed or already waited at.
    var handled: Bool = false
}

enum TrafficStops {

    /// A node counts as "on the route" if it is at most this far from it.
    static let maxDistanceFromRoute: CLLocationDistance = 15
    /// Several signal nodes at one junction are merged into one stop.
    static let mergeDistance: CLLocationDistance = 35
    /// No stops right at the start or the end of the route.
    static let edgeMargin: CLLocationDistance = 25

    static let redLightChance = 0.5
    static let redLightWait: ClosedRange<TimeInterval> = 10...45
    static let stopSignWait: ClosedRange<TimeInterval> = 1.5...4

    // MARK: - Build

    static func build(
        from nodes: [TrafficControlNode],
        coords: [CLLocationCoordinate2D],
        cumulative: [CLLocationDistance]
    ) -> [TrafficStop] {
        guard coords.count >= 2, coords.count == cumulative.count, !nodes.isEmpty else { return [] }
        let total = cumulative.last ?? 0

        var found: [(odometer: CLLocationDistance, kind: TrafficControlKind)] = []
        for node in nodes {
            guard let odo = project(node.coordinate, coords: coords, cumulative: cumulative) else { continue }
            guard odo > edgeMargin, odo < total - edgeMargin else { continue }
            found.append((odo, node.kind))
        }
        found.sort { $0.odometer < $1.odometer }

        var merged: [(odometer: CLLocationDistance, kind: TrafficControlKind)] = []
        for item in found {
            if let last = merged.last, item.odometer - last.odometer < mergeDistance {
                if item.kind == .signal {
                    merged[merged.count - 1].kind = .signal
                }
                continue
            }
            merged.append(item)
        }

        return merged.map { item in
            var stop = TrafficStop(odometer: item.odometer, kind: item.kind, willStop: false, wait: 0)
            randomize(&stop)
            return stop
        }
    }

    /// New red/green decisions, e.g. when a looped route starts again.
    static func reroll(_ stops: inout [TrafficStop]) {
        for i in stops.indices {
            stops[i].handled = false
            randomize(&stops[i])
        }
    }

    private static func randomize(_ stop: inout TrafficStop) {
        switch stop.kind {
        case .signal:
            stop.willStop = Double.random(in: 0..<1) < redLightChance
            stop.wait = stop.willStop ? TimeInterval.random(in: redLightWait) : 0
        case .stopSign:
            stop.willStop = true
            stop.wait = TimeInterval.random(in: stopSignWait)
        }
    }

    // MARK: - Geometry

    /// Odometer of the closest point on the route, or nil if the node is too far away.
    private static func project(
        _ point: CLLocationCoordinate2D,
        coords: [CLLocationCoordinate2D],
        cumulative: [CLLocationDistance]
    ) -> CLLocationDistance? {
        let metersPerDegLat = 110_540.0
        let metersPerDegLon = 111_320.0 * cos(point.latitude * .pi / 180)

        func local(_ c: CLLocationCoordinate2D) -> (x: Double, y: Double) {
            ((c.longitude - point.longitude) * metersPerDegLon,
             (c.latitude - point.latitude) * metersPerDegLat)
        }

        var best: (dist: Double, odo: CLLocationDistance)?
        for i in 0..<(coords.count - 1) {
            let a = local(coords[i])
            let b = local(coords[i + 1])
            let dx = b.x - a.x
            let dy = b.y - a.y
            let lenSq = dx * dx + dy * dy
            var t = 0.0
            if lenSq > 0 {
                t = min(max(-(a.x * dx + a.y * dy) / lenSq, 0), 1)
            }
            let px = a.x + t * dx
            let py = a.y + t * dy
            let dist = (px * px + py * py).squareRoot()
            if dist <= maxDistanceFromRoute, dist < (best?.dist ?? .greatestFiniteMagnitude) {
                let segLen = cumulative[i + 1] - cumulative[i]
                best = (dist, cumulative[i] + t * segLen)
            }
        }
        return best?.odo
    }
}
