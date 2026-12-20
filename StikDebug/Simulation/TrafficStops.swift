import Foundation
import CoreLocation

// MARK: - Traffic lights and stop signs along a route
//
// Real traffic signals and stop signs come from OpenStreetMap (fetched together
// with the speed limits in RoutePlayer). Each one is projected onto the route so
// the player knows at which odometer distance it sits. When the route is
// prepared, every light is randomly red or green; a red light or a stop sign
// makes the car brake smoothly, wait, and pull away again.
//
// Queues (Rückstau): at a red light there can be cars in front. The car then
// stops some metres before the line, pulls away a little later when it turns
// green, and with a long queue sometimes only gets through on the next green.
// How often lights are red and how long queues get comes from TrafficSettingsStore.

enum TrafficControlKind {
    case signal
    case stopSign
}

struct TrafficControlNode {
    let coordinate: CLLocationCoordinate2D
    let kind: TrafficControlKind
    /// The roads this light / sign sits on: the road's bearing at this point
    /// (in the direction the road is drawn in OpenStreetMap) and its one-way
    /// setting (0 = both directions, 1 = only along, -1 = only against).
    var roads: [(bearing: Double, oneway: Int)] = []
    /// OpenStreetMap "direction" tag: 1 = only for traffic along the road,
    /// -1 = only against it, 0 = for everyone.
    var directionTag: Int = 0
    /// OpenStreetMap id (0 = unknown), used by the saved list.
    var osmID: Int = 0

    /// Does this light / sign apply to a car driving in `travelBearing`?
    /// Lights that only face the other direction, and lights on the other
    /// carriageway of a divided road, don't count.
    func applies(toTravelBearing travelBearing: Double) -> Bool {
        func diff(_ a: Double, _ b: Double) -> Double {
            let d = abs((a - b).truncatingRemainder(dividingBy: 360))
            return d > 180 ? 360 - d : d                 // 0 … 180
        }
        // Only roads running (roughly) the same way as the route matter;
        // a crossing road at the same junction says nothing about us.
        let aligned = roads.filter {
            let d = diff($0.bearing, travelBearing)
            return d < 35 || d > 145
        }
        guard !aligned.isEmpty else { return true }

        func goingAlong(_ road: (bearing: Double, oneway: Int)) -> Bool {
            diff(road.bearing, travelBearing) < 90
        }
        if directionTag != 0 {
            return aligned.contains { goingAlong($0) == (directionTag == 1) }
        }
        return aligned.contains { road in
            road.oneway == 0 || (road.oneway == 1) == goingAlong(road)
        }
    }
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
    /// Cars waiting in front of us: we stop this many metres before the line.
    var queueOffset: CLLocationDistance = 0
    /// Long queue: after the first green we only roll up to the line and wait again.
    var secondRed: Bool = false

    /// Where the car actually stops (the line, or the end of the queue).
    var stopPoint: CLLocationDistance { odometer - queueOffset }
}

enum TrafficStops {

    /// A node counts as "on the route" if it is at most this far from it.
    static let maxDistanceFromRoute: CLLocationDistance = 15
    /// Several signal nodes at one junction are merged into one stop.
    static let mergeDistance: CLLocationDistance = 35
    /// No stops right at the start or the end of the route.
    static let edgeMargin: CLLocationDistance = 25

    static let redLightWait: ClosedRange<TimeInterval> = 10...45
    /// Space one waiting car takes up (car + gap).
    static let carLength: CLLocationDistance = 7
    /// Most cars that can be queued in front of us.
    static let maxQueuedCars = 9
    /// Each car in front pulls away a moment before we can.
    static let pullAwayDelayPerCar: TimeInterval = 1.2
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
            // Skip lights for the other direction / the other carriageway.
            let travelBearing = RouteGeometry.position(at: odo, coords: coords, cumulative: cumulative).bearing
            guard node.applies(toTravelBearing: travelBearing) else { continue }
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

        var stops = merged.map { item in
            TrafficStop(odometer: item.odometer, kind: item.kind, willStop: false, wait: 0)
        }
        for i in stops.indices {
            randomize(&stops, at: i)
        }
        return stops
    }

    /// New red/green decisions, e.g. when a looped route starts again.
    static func reroll(_ stops: inout [TrafficStop]) {
        for i in stops.indices {
            stops[i].handled = false
            randomize(&stops, at: i)
        }
    }

    /// New red/green decisions for the stops still ahead, after the traffic
    /// settings were changed while driving. Stops closer than `from` (the car
    /// is already braking for them) and the `keep` stop (the light the car is
    /// waiting at right now) are left alone.
    static func rerollAhead(_ stops: inout [TrafficStop], from: CLLocationDistance, keep: Int?) {
        for i in stops.indices where !stops[i].handled && i != keep && stops[i].odometer > from {
            randomize(&stops, at: i)
        }
    }

    private static func randomize(_ stops: inout [TrafficStop], at i: Int) {
        var stop = stops[i]
        stop.queueOffset = 0
        stop.secondRed = false

        switch stop.kind {
        case .signal:
            stop.willStop = Double.random(in: 0..<1) < TrafficSettingsStore.effectiveRedLightChance
            stop.wait = stop.willStop ? TimeInterval.random(in: redLightWait) : 0

            let queue = TrafficSettingsStore.effectiveQueues
            if stop.willStop, queue > 0, Double.random(in: 0..<1) < 0.3 + 0.6 * queue {
                // Cars in front: 1 … up to 9 depending on the slider.
                let most = max(1, Int((Double(maxQueuedCars) * queue).rounded()))
                var cars = Int.random(in: 1...most)

                // Don't let the queue reach back past the previous stop or the route start.
                let previous = i > 0 ? stops[i - 1].odometer : 0
                let room = max(0, stop.odometer - previous - edgeMargin)
                cars = min(cars, Int(room / carLength))

                if cars > 0 {
                    stop.queueOffset = Double(cars) * carLength
                    stop.wait += Double(cars) * pullAwayDelayPerCar
                    // Long queue: sometimes we don't make it on the first green.
                    if cars >= 4 {
                        stop.secondRed = Double.random(in: 0..<1) < 0.15 + 0.35 * queue
                    }
                }
            }
        case .stopSign:
            stop.willStop = true
            stop.wait = TimeInterval.random(in: stopSignWait)
        }
        stops[i] = stop
    }

    /// The light turned green while we were stuck in a long queue: roll up to
    /// the line and wait for the next green there.
    static func startSecondRed(_ stop: inout TrafficStop) {
        stop.queueOffset = 0
        stop.secondRed = false
        stop.wait = TimeInterval.random(in: redLightWait)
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

// MARK: - Saved traffic lights
//
// Every light and stop sign loaded from a map server is kept in a small file on
// the phone. When the servers are busy, lights near the route are taken from
// there, so routes you have driven before still have their lights.

enum TrafficLightCache {
    private struct Entry: Codable {
        let id: Int
        let lat: Double
        let lon: Double
        let signal: Bool
        let dir: Int
        let roads: [[Double]]          // [bearing, oneway]
    }

    /// Keep at most this many (oldest are dropped first).
    private static let maxEntries = 30_000
    private static let lock = NSLock()

    private static var fileURL: URL? {
        guard let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return nil }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("routesim-traffic-lights.json")
    }

    private static func readAll() -> [Entry] {
        guard let url = fileURL, let data = try? Data(contentsOf: url) else { return [] }
        return (try? JSONDecoder().decode([Entry].self, from: data)) ?? []
    }

    static func store(_ nodes: [TrafficControlNode]) {
        let fresh = nodes.filter { $0.osmID != 0 }
        guard !fresh.isEmpty, let url = fileURL else { return }
        lock.lock(); defer { lock.unlock() }
        let freshIDs = Set(fresh.map(\.osmID))
        var all = readAll().filter { !freshIDs.contains($0.id) }
        all += fresh.map { n in
            Entry(id: n.osmID,
                  lat: n.coordinate.latitude,
                  lon: n.coordinate.longitude,
                  signal: n.kind == .signal,
                  dir: n.directionTag,
                  roads: n.roads.map { [$0.bearing, Double($0.oneway)] })
        }
        if all.count > maxEntries {
            all.removeFirst(all.count - maxEntries)
        }
        if let data = try? JSONEncoder().encode(all) {
            try? data.write(to: url, options: .atomic)
        }
    }

    /// Saved lights inside the area of the route (a little wider).
    static func nodes(near coords: [CLLocationCoordinate2D]) -> [TrafficControlNode] {
        guard let minLat = coords.map(\.latitude).min(), let maxLat = coords.map(\.latitude).max(),
              let minLon = coords.map(\.longitude).min(), let maxLon = coords.map(\.longitude).max()
        else { return [] }
        let pad = 0.001
        lock.lock(); defer { lock.unlock() }
        return readAll().compactMap { e in
            guard e.lat >= minLat - pad, e.lat <= maxLat + pad,
                  e.lon >= minLon - pad, e.lon <= maxLon + pad else { return nil }
            var node = TrafficControlNode(
                coordinate: CLLocationCoordinate2D(latitude: e.lat, longitude: e.lon),
                kind: e.signal ? .signal : .stopSign)
            node.directionTag = e.dir
            node.osmID = e.id
            node.roads = e.roads.compactMap { r in
                r.count == 2 ? (bearing: r[0], oneway: Int(r[1])) : nil
            }
            return node
        }
    }
}
