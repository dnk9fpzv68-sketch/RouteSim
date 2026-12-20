import Foundation
import CoreLocation
import Combine

// MARK: - Live stats published to the UI

struct RouteStats {
    var speedMps: Double = 0
    var speedMph: Double { speedMps * 2.23694 }
    var speedKmh: Double { speedMps * 3.6 }
    var course: CLLocationDirection = 0
    var odometer: CLLocationDistance = 0
    var totalDistance: CLLocationDistance = 0
    var elapsed: TimeInterval = 0
    var progress: Double = 0        // 0–1
    var eta: TimeInterval = 0       // seconds remaining at current speed
    /// Seconds left while waiting at a red light or stop sign (0 = not waiting).
    var waitRemaining: TimeInterval = 0
    /// What the car is waiting at, if anything.
    var waitingAt: TrafficControlKind?
    /// Stuck in a (random) traffic jam right now.
    var inTrafficJam: Bool = false
    /// Seconds until the jam clears.
    var jamRemaining: TimeInterval = 0
    /// Drive only: show traffic-light info instead of the course.
    var showsTrafficInfo: Bool = false
    /// Traffic lights still ahead on the route (red and green).
    var lightsAhead: Int = 0
    /// The map server did not answer: no traffic lights and no speed limits on this route.
    var mapDataMissing: Bool = false
    /// Traffic lights are still being loaded.
    var mapLoading: Bool = false
    /// What happened while loading traffic lights / speed limits (shown small under the stats).
    var mapStatus: String = ""
}

/// One traffic light or stop sign, as a small icon on the map.
struct TrafficLightMarker: Identifiable {
    let id: Int
    let coordinate: CLLocationCoordinate2D
    let kind: TrafficControlKind
    /// The light will be red when the car gets there.
    let isRed: Bool
    /// The car is already past it.
    let passed: Bool
}

// MARK: - RoutePlayer
//
// Fixed-cadence (1 Hz wall-clock) location player.
// Uses a DispatchSourceTimer so there is no drift from accumulated Task.sleep delays.
//
// Speed and course are NOT sent to the device (the FFI only accepts lat/lon).
// They are computed here for the HUD and to drive the dynamics model — CoreLocation
// derives speed/course from the rate of change between successive injected fixes.
//
// Driving model:
//   • The user picks a target speed (cruiseSpeedOverride), optionally capped by
//     OSM speed limits.
//   • The car looks ahead and brakes smoothly *before* slower sections, sharp
//     turns, red lights and stop signs, instead of only once it is inside them.
//   • Red lights / stop signs: the car stops exactly at the line (or at the end
//     of the queue in front of it), waits, and pulls away again (TrafficStops).
//   • Random traffic jams, mostly on fast roads: slow traffic or stop-and-go.
//   • While standing still the GPS point drifts a few metres (GPSWobble).
//   • How much of all this happens is set in TrafficSettingsStore (sliders + night mode).

@MainActor
final class RoutePlayer: ObservableObject {

    // MARK: - Inputs (set before calling prepare())
    var waypoints: [CLLocationCoordinate2D] = []
    var profile: MovementProfile = .drive
    var speedMultiplier: Double = 1.0   // 0.5–10x
    var loop: Bool = false
    var onRouteFinished: (() -> Void)?

    // MARK: - Driving settings (can be changed while playing)
    /// Target speed chosen by the user (m/s). nil = use the profile's cruise speed.
    var cruiseSpeedOverride: CLLocationSpeed?
    /// Stay at or below the road's speed limit (from OpenStreetMap).
    var followSpeedLimits: Bool = true
    /// Stop at red traffic lights and stop signs (Drive only).
    var stopAtTrafficControls: Bool = true

    // MARK: - State
    @Published private(set) var isPlaying = false
    @Published private(set) var isPreparing = false
    @Published private(set) var stats = RouteStats()
    @Published private(set) var currentCoordinate: CLLocationCoordinate2D?
    @Published private(set) var prepareError: String?
    /// Traffic lights / stop signs on the route, for the little icons on the map.
    @Published private(set) var trafficMarkers: [TrafficLightMarker] = []
    private var markersPassedCount = -1

    /// True when a route is paused somewhere in the middle and can simply continue.
    var canResume: Bool {
        let total = cumulative.last ?? 0
        return !densified.isEmpty && odometer > 0 && odometer < total
    }

    // MARK: - Tick configuration
    private let tickInterval: TimeInterval = 1.0

    // MARK: - Prepared route data
    private var densified: [CLLocationCoordinate2D] = []
    private var cumulative: [CLLocationDistance] = []
    private var roadLimits: [CLLocationSpeed?] = []     // one per densified segment (OSM)
    private var turnFactors: [Double] = []              // one per densified segment, 0–1
    private var trafficStops: [TrafficStop] = []
    private var mapDataLoaded = true                    // false = map server did not answer
    private var mapStatus = ""                          // what happened while loading map data
    private var mapLoading = false                      // still trying to load map data
    private var routeToken = 0                          // changes with every new route
    private var mapRetryTask: Task<Void, Never>?
    private var busAnchors: [BusStopAnchor] = []
    private var busStopStartTimes: [Int: TimeInterval] = [:]

    // MARK: - Playback state
    private var odometer: CLLocationDistance = 0
    private var currentSpeed: CLLocationSpeed = 0
    private var elapsedTime: TimeInterval = 0
    private var waitRemaining: TimeInterval = 0
    private var waitingStopIndex: Int?
    private var jitterState: Double = 0
    private var tickSource: DispatchSourceTimer?

    // MARK: - Traffic jam state
    private enum JamPhase { case slow, stand, crawl }
    private var jamRemaining: TimeInterval = 0          // > 0 = in a jam
    private var jamPhase: JamPhase = .slow
    private var jamPhaseRemaining: TimeInterval = 0
    private var jamSpeed: CLLocationSpeed = 0
    private var jamIsStopAndGo = false
    private var jamCooldown: TimeInterval = 0           // no new jam right after one

    // MARK: - Pace variation ("foot off the gas" now and then)
    private var paceFactor: Double = 1                  // applied to cruise speed, eases toward paceTarget
    private var paceTarget: Double = 1
    private var paceRemaining: TimeInterval = 0         // > 0 = currently driving a bit slower
    private var paceCooldown: TimeInterval = 30

    private let simulator = LocationSimulator.shared

    // MARK: - Prepare

    func prepare() async {
        guard !waypoints.isEmpty else { return }
        routeToken += 1
        mapRetryTask?.cancel()
        isPreparing = true
        prepareError = nil

        let densified = RouteGeometry.densify(waypoints, maxStepMeters: maxStepMeters())
        let cumulative = RouteGeometry.cumulativeDistances(densified)
        let total = cumulative.last ?? 0
        let segmentCount = max(1, densified.count - 1)

        // Speed limits and traffic lights are NOT waited for: the route starts
        // right away and they are loaded in the background (startMapLoad).
        let limits = [CLLocationSpeed?](repeating: nil, count: segmentCount)
        let needsMapData = profile.useRoadSpeedLimits

        // Turn slowdown as a factor, so the target speed can change while playing.
        var factors = [Double](repeating: 1, count: segmentCount)
        for i in 0..<segmentCount {
            let angle = RouteGeometry.turnAngle(at: i + 1, coords: densified)
            factors[i] = DrivingDynamics.turnTargetSpeed(
                baseCruise: 1,
                upcomingTurnAngle: angle,
                factor: profile.turnSlowdownFactor
            )
        }

        self.densified = densified
        self.cumulative = cumulative
        self.roadLimits = limits
        self.turnFactors = factors
        self.trafficStops = []
        self.mapDataLoaded = !needsMapData
        self.mapLoading = needsMapData
        self.mapStatus = needsMapData ? "Ampeln werden geladen …" : ""
        self.busAnchors = []
        self.odometer = 0
        self.currentSpeed = 0
        self.elapsedTime = 0
        self.busStopStartTimes = [:]
        self.resetWaiting()
        self.stats = RouteStats(totalDistance: total)
        self.publishMarkers()
        self.isPreparing = false

        if needsMapData {
            startMapLoad()
        }
    }

    // MARK: - Load traffic lights and speed limits in the background

    /// Loads speed limits and traffic lights while the route is already running.
    /// If the map servers don't answer, lights saved from earlier drives are used,
    /// and it keeps trying every 20 s (up to ~5 min). Lights the car is already
    /// too close to for a calm stop are skipped.
    private func startMapLoad() {
        mapRetryTask?.cancel()
        let token = routeToken
        let coords = densified
        let segmentCount = max(1, coords.count - 1)
        let withLights = profile.mode == .drive
        mapRetryTask = Task { [weak self] in
            var lightsDone = !withLights
            var limitsDone = false
            for attempt in 0..<15 {
                if attempt > 0 {
                    try? await Task.sleep(nanoseconds: 20_000_000_000)
                }
                if Task.isCancelled { return }
                guard let player = self, player.routeToken == token else { return }

                // Lights first: they matter most and their query is tiny.
                if !lightsDone {
                    if attempt > 0 {
                        player.mapStatus = "Ampeln: neuer Versuch \(attempt) …"
                    }
                    let lights = await OSMRoadData.fetchLights(for: coords)
                    if Task.isCancelled || player.routeToken != token { return }
                    player.mapStatus = lights.status
                    if lights.loaded {
                        player.applyLoadedControls(lights.controls)
                        // Saved lights: keep trying for fresh ones from a server.
                        lightsDone = !lights.fromCache
                    }
                }

                if !limitsDone, let limits = await OSMRoadData.fetchLimits(for: coords) {
                    if Task.isCancelled || player.routeToken != token { return }
                    if limits.count == segmentCount {
                        player.roadLimits = limits
                    }
                    limitsDone = true
                }

                if lightsDone && limitsDone { return }
            }
            if let player = self, player.routeToken == token {
                player.mapLoading = false
            }
        }
    }

    private func applyLoadedControls(_ controls: [TrafficControlNode]) {
        var stops = TrafficStops.build(from: controls, coords: densified, cumulative: cumulative)
        // Distance needed to stop calmly from the current speed, plus a bit.
        let tooClose = odometer + currentSpeed * currentSpeed / (2 * 2.0) + 20
        for i in stops.indices where stops[i].odometer < tooClose {
            stops[i].handled = true
            stops[i].willStop = false
        }
        // Don't drop a light the car is waiting at right now.
        if waitRemaining > 0, let idx = waitingStopIndex, trafficStops.indices.contains(idx) {
            let current = trafficStops[idx]
            stops.removeAll { abs($0.odometer - current.odometer) < TrafficStops.mergeDistance }
            stops.append(current)
            stops.sort { $0.odometer < $1.odometer }
            waitingStopIndex = stops.firstIndex { $0.odometer == current.odometer }
        }
        trafficStops = stops
        mapDataLoaded = true
        mapLoading = false
        publishMarkers()
    }

    // MARK: - Map icons

    /// Rebuilds the traffic-light icons (position, red/green, already passed).
    private func publishMarkers() {
        guard densified.count >= 2 else {
            trafficMarkers = []
            markersPassedCount = 0
            return
        }
        trafficMarkers = trafficStops.enumerated().map { i, stop in
            let (coord, _) = RouteGeometry.position(
                at: stop.odometer, coords: densified, cumulative: cumulative)
            return TrafficLightMarker(
                id: i,
                coordinate: coord,
                kind: stop.kind,
                isRed: stop.willStop,
                passed: stop.odometer < odometer
            )
        }
        markersPassedCount = trafficStops.filter { $0.odometer < odometer }.count
    }

    /// Only redraw the icons when the car has just passed one.
    private func refreshMarkersIfNeeded() {
        let passed = trafficStops.filter { $0.odometer < odometer }.count
        if passed != markersPassedCount {
            publishMarkers()
        }
    }

    // MARK: - Playback controls

    func play() {
        if profile.mode == .standstill {
            guard let coord = waypoints.first, !isPlaying else { return }
            currentCoordinate = coord
            isPlaying = true
            simulator.stopHold()
            Task { _ = await simulator.setLocation(coord) }
            simulator.startHold(at: coord)
            return
        }

        guard !densified.isEmpty, !isPlaying else { return }
        isPlaying = true
        simulator.stopHold()
        startTick()
    }

    func pause() {
        guard isPlaying else { return }
        isPlaying = false
        stopTick()
        if let coord = currentCoordinate {
            simulator.startHold(at: coord)
        }
    }

    func stop() {
        isPlaying = false
        stopTick()
        simulator.clear()
        odometer = 0
        currentSpeed = 0
        elapsedTime = 0
        busStopStartTimes = [:]
        resetWaiting()
        TrafficStops.reroll(&trafficStops)
        currentCoordinate = nil
        stats = RouteStats(totalDistance: cumulative.last ?? 0)
        publishMarkers()
    }

    /// Ends the current route but keeps the device at the last simulated position
    /// (keep-alive hold) instead of clearing it. Used when the user starts a new
    /// route, so the location does not snap back to the real GPS in between.
    /// `currentCoordinate` is kept so the next route can start from it.
    func stopKeepingLocation() {
        let last = currentCoordinate
        isPlaying = false
        stopTick()
        odometer = 0
        currentSpeed = 0
        elapsedTime = 0
        busStopStartTimes = [:]
        resetWaiting()
        TrafficStops.reroll(&trafficStops)
        stats = RouteStats(totalDistance: cumulative.last ?? 0)
        trafficMarkers = []                 // the old route is gone
        routeToken += 1
        mapRetryTask?.cancel()
        if let last {
            simulator.startHold(at: last)
        }
    }

    func scrub(to progress: Double) {
        let total = cumulative.last ?? 0
        guard total > 0 else { return }
        odometer = min(max(progress, 0), 1) * total
        resetWaiting()
        // Stops behind the new position count as passed, the ones ahead are live again.
        for i in trafficStops.indices {
            trafficStops[i].handled = trafficStops[i].odometer < odometer
        }
        let (coord, bearing) = RouteGeometry.position(
            at: odometer, coords: densified, cumulative: cumulative)
        currentCoordinate = coord
        if !isPlaying {
            simulator.startHold(at: coord)
        }
        updateStats(speed: currentSpeed, bearing: bearing)
        publishMarkers()
    }

    // MARK: - Inject bus stops (called by SimulateViewModel after GTFSService resolves)

    func setBusAnchors(_ anchors: [BusStopAnchor]) {
        busAnchors = anchors
        busStopStartTimes = [:]
    }

    // MARK: - Private tick engine

    private func startTick() {
        stopTick()
        let source = DispatchSource.makeTimerSource(queue: .main)
        source.schedule(deadline: .now() + tickInterval, repeating: tickInterval, leeway: .milliseconds(50))
        source.setEventHandler { [weak self] in
            self?.tick()
        }
        source.resume()
        tickSource = source
    }

    private func stopTick() {
        tickSource?.cancel()
        tickSource = nil
    }

    private func tick() {
        guard isPlaying, !densified.isEmpty else { return }

        let total = cumulative.last ?? 0
        guard total > 0 else { stop(); return }

        let scaledDt = tickInterval * speedMultiplier
        elapsedTime += tickInterval

        // Waiting at a red light / stop sign: stand still, keep sending the position.
        if waitRemaining > 0 {
            waitRemaining -= scaledDt
            currentSpeed = 0
            if waitRemaining <= 0 {
                waitRemaining = 0
                if let idx = waitingStopIndex, trafficStops.indices.contains(idx) {
                    if trafficStops[idx].secondRed {
                        // Green, but the queue was too long: roll up to the line
                        // and wait for the next green there.
                        TrafficStops.startSecondRed(&trafficStops[idx])
                    } else {
                        trafficStops[idx].handled = true
                    }
                }
                waitingStopIndex = nil
            }
            sendPosition(speed: 0)
            return
        }

        // Bus dwell check
        var dwelling = false
        if profile.mode == .bus, !busAnchors.isEmpty {
            let result = BusDwell.activeDwell(
                odometer: odometer,
                elapsed: elapsedTime,
                stopStartTimes: &busStopStartTimes,
                anchors: busAnchors
            )
            dwelling = result.isDwelling
        }

        // Target speed: look ahead and brake early for slower sections and stops.
        let segIndex = segmentIndex(at: odometer)
        if !dwelling {
            updateJam(segment: segIndex, dt: scaledDt)
        }
        updatePace(dt: scaledDt)
        let nextStop = nextStopIndex()
        let targetSpeed: CLLocationSpeed = dwelling ? 0 : plannedTarget(segment: segIndex, nextStop: nextStop)

        // Ramp speed (accelerating gets gentler at higher speeds, like a real car)
        let accel = currentSpeed > 14 ? profile.acceleration * 0.6 : profile.acceleration
        currentSpeed = DrivingDynamics.nextSpeed(
            current: currentSpeed,
            target: targetSpeed,
            acceleration: accel,
            braking: profile.braking,
            dt: scaledDt
        )

        // Smooth, slowly drifting speed variation instead of per-second noise.
        jitterState = jitterState * 0.85 + Double.random(in: -1...1) * 0.15
        var moveSpeed = currentSpeed
        if targetSpeed > 0.5, currentSpeed > 0.5 {
            moveSpeed = max(0, currentSpeed * (1 + profile.speedJitter * 3 * jitterState))
        }

        // Advance odometer (paused at dwell = don't move)
        let advance = dwelling ? 0 : moveSpeed * scaledDt

        // Arrive at a red light / stop sign: stop exactly at the line.
        if let idx = nextStop {
            let distanceToStop = trafficStops[idx].stopPoint - odometer
            if distanceToStop <= advance + 0.5 {
                odometer = max(odometer, trafficStops[idx].stopPoint)
                currentSpeed = 0
                waitRemaining = trafficStops[idx].wait
                waitingStopIndex = idx
                sendPosition(speed: 0)
                return
            }
        }

        odometer += advance

        // End of route
        if odometer >= total {
            odometer = total
            let (coord, bearing) = RouteGeometry.position(
                at: odometer, coords: densified, cumulative: cumulative)
            currentCoordinate = coord
            updateStats(speed: moveSpeed, bearing: bearing)
            Task { _ = await simulator.setLocation(coord) }

            if loop {
                odometer = 0
                currentSpeed = 0
                busStopStartTimes = [:]
                resetWaiting()
                TrafficStops.reroll(&trafficStops)
            } else {
                isPlaying = false
                stopTick()
                simulator.startHold(at: coord)
                onRouteFinished?()
            }
            return
        }

        sendPosition(speed: moveSpeed)
    }

    private func sendPosition(speed: CLLocationSpeed) {
        let (coord, bearing) = RouteGeometry.position(
            at: odometer, coords: densified, cumulative: cumulative)
        currentCoordinate = coord
        updateStats(speed: speed, bearing: bearing)
        refreshMarkersIfNeeded()
        // GPS wobble while standing (red light, jam), fading out as the car moves.
        let wobbleStrength = 1 - speed / 2
        let sent = GPSWobble.shared.apply(to: coord, dt: tickInterval, strength: wobbleStrength)
        Task { _ = await simulator.setLocation(sent) }
    }

    // MARK: - Traffic jams

    /// Starts, advances and ends random traffic jams.
    private func updateJam(segment: Int, dt: TimeInterval) {
        if jamRemaining > 0 {
            jamRemaining -= dt
            jamPhaseRemaining -= dt
            if jamRemaining <= 0 {
                jamRemaining = 0
                jamCooldown = TimeInterval.random(in: 120...300)
                return
            }
            if jamPhaseRemaining <= 0 {
                if jamIsStopAndGo {
                    if jamPhase == .stand {
                        jamPhase = .crawl                                       // roll a bit
                        jamPhaseRemaining = TimeInterval.random(in: 8...25)
                        jamSpeed = Double.random(in: 5...15) / 3.6
                    } else {
                        jamPhase = .stand                                       // stand again
                        jamPhaseRemaining = TimeInterval.random(in: 20...60)
                        jamSpeed = 0
                    }
                } else {
                    jamPhaseRemaining = TimeInterval.random(in: 15...40)        // slow, speed varies
                    jamSpeed = Double.random(in: 10...30) / 3.6
                }
            }
            return
        }

        if jamCooldown > 0 {
            jamCooldown -= dt
            return
        }

        let density = TrafficSettingsStore.effectiveJams
        guard density > 0, profile.mode == .drive, currentSpeed > 5 else { return }

        // Fast road = limit (or, without one, the chosen speed) of 70 km/h or more.
        let roadSpeed = roadLimits.indices.contains(segment) ? (roadLimits[segment] ?? userCruise) : userCruise
        let fastRoad = roadSpeed >= 70 / 3.6

        // Full slider: on average one jam every 5 minutes on fast roads, 4× rarer on small roads.
        let meanInterval = 300 / density * (fastRoad ? 1 : 4)
        guard Double.random(in: 0..<1) < dt / meanInterval else { return }

        jamIsStopAndGo = Double.random(in: 0..<1) < (fastRoad ? 0.45 : 0.25)
        if jamIsStopAndGo {
            jamRemaining = TimeInterval.random(in: 120...300)
            jamPhase = .crawl                       // slow down to the end of the jam first
            jamPhaseRemaining = TimeInterval.random(in: 10...20)
            jamSpeed = Double.random(in: 8...15) / 3.6
        } else {
            jamRemaining = TimeInterval.random(in: 60...180)
            jamPhase = .slow
            jamPhaseRemaining = TimeInterval.random(in: 15...40)
            jamSpeed = Double.random(in: 10...30) / 3.6
        }
    }

    private func resetWaiting() {
        waitRemaining = 0
        waitingStopIndex = nil
        jamRemaining = 0
        jamPhaseRemaining = 0
        jamCooldown = 0
        paceFactor = 1
        paceTarget = 1
        paceRemaining = 0
        paceCooldown = 30
    }

    // MARK: - Pace variation

    /// Now and then the driver gets a little slower than the chosen speed for a
    /// short while (e.g. 50 → ~43 km/h) and then speeds up again. The change is
    /// eased in and out over several seconds so it never looks like a jump.
    private func updatePace(dt: TimeInterval) {
        let strength = TrafficSettingsStore.paceVariation

        if paceRemaining > 0 {
            paceRemaining -= dt
            if paceRemaining <= 0 {
                paceRemaining = 0
                paceTarget = 1
                paceCooldown = TimeInterval.random(in: 20...45)
            }
        } else if paceCooldown > 0 {
            paceCooldown -= dt
        } else if strength > 0,
                  profile.mode == .drive,
                  jamRemaining <= 0,
                  currentSpeed > 5 {
            // Middle slider: on average about every 2 minutes, full slider about every minute.
            let meanInterval = 60 + 120 * (1 - strength)
            if Double.random(in: 0..<1) < dt / meanInterval {
                // Middle slider: up to ~17 % slower, full slider: up to 25 %.
                let maxDrop = 0.10 + 0.15 * strength
                paceTarget = 1 - maxDrop * Double.random(in: 0.5...1)
                paceRemaining = TimeInterval.random(in: 8...30)
            }
        }
        if strength <= 0 {
            paceTarget = 1
            paceRemaining = 0
        }

        // Ease gently: lifting the foot takes ~5–10 s, picking up speed again a bit longer.
        let rate = (paceFactor > paceTarget ? 0.02 : 0.015) * dt
        if paceFactor > paceTarget {
            paceFactor = max(paceTarget, paceFactor - rate)
        } else {
            paceFactor = min(paceTarget, paceFactor + rate)
        }
    }

    // MARK: - Traffic settings changed (sliders / night mode)

    /// Re-decides the red lights and queues still ahead with the new settings.
    /// The jam chance is read every tick, so it needs nothing here.
    func applyTrafficSettings() {
        // Leave lights within 300 m alone: the car may already be braking for them.
        TrafficStops.rerollAhead(&trafficStops, from: odometer + 300, keep: waitingStopIndex)
        if TrafficSettingsStore.effectiveJams <= 0 {
            jamRemaining = 0
        }
        publishMarkers()
    }

    // MARK: - Speed planning

    private var userCruise: CLLocationSpeed {
        cruiseSpeedOverride ?? profile.cruiseSpeed
    }

    private var speedCeiling: CLLocationSpeed {
        max(profile.maxSpeed, userCruise * 1.1)
    }

    /// Speed the car wants on segment `i`, ignoring what comes later.
    private func baseTarget(forSegment i: Int) -> CLLocationSpeed {
        var v = userCruise
        let limit: CLLocationSpeed? = roadLimits.indices.contains(i) ? roadLimits[i] : nil
        if let limit {
            if cruiseSpeedOverride == nil {
                v = limit                       // original behaviour: follow the road
            } else if followSpeedLimits {
                v = min(v, limit)               // user speed, but never above the limit
            }
        }
        if profile.mode == .drive {
            v *= paceFactor                     // sometimes a little slower, like a real driver
        }
        if turnFactors.indices.contains(i) {
            v *= turnFactors[i]
        }
        if profile.mode == .drive {
            // Keep Life360's "driving" detection happy while cruising and turning.
            v = max(v, min(userCruise, DrivingDynamics.minimumDrivingSpeedMps))
        }
        return min(v, speedCeiling)
    }

    /// Target speed now, braking early enough for anything slower ahead.
    private func plannedTarget(segment: Int, nextStop: Int?) -> CLLocationSpeed {
        var target = baseTarget(forSegment: segment)
        // Plan with less than full braking so the car can always follow the curve.
        let planBrake = max(profile.braking * 0.7, 0.3)
        let horizon = min(1500, speedCeiling * speedCeiling / (2 * planBrake) + 60)

        var j = segment + 1
        while j < cumulative.count - 1 {
            let distance = cumulative[j] - odometer
            if distance > horizon { break }
            let v = baseTarget(forSegment: j)
            target = min(target, (v * v + 2 * planBrake * max(distance, 0)).squareRoot())
            j += 1
        }

        if let idx = nextStop {
            let distance = trafficStops[idx].stopPoint - odometer
            if distance <= horizon {
                target = min(target, (2 * planBrake * max(distance - 1, 0)).squareRoot())
            }
        }
        if jamRemaining > 0 {
            target = min(target, jamSpeed)
        }

        // Arriving at the destination: brake gently (like a normal driver,
        // not an emergency stop) and roll the last metres at walking pace.
        if !loop, profile.mode != .standstill, let total = cumulative.last {
            let arriveBrake = min(planBrake, 1.0)        // m/s² – calm braking
            let toEnd = max(total - odometer, 0)
            let arriveSpeed = max((2 * arriveBrake * toEnd).squareRoot(), 1.2)
            target = min(target, arriveSpeed)
        }
        return max(target, 0)
    }

    /// Next red light / stop sign ahead that the car has to stop at.
    private func nextStopIndex() -> Int? {
        guard stopAtTrafficControls, profile.mode == .drive else { return nil }
        return trafficStops.firstIndex { stop in
            stop.willStop && !stop.handled && stop.stopPoint >= odometer - 0.5
        }
    }

    private func updateStats(speed: CLLocationSpeed, bearing: CLLocationDirection) {
        let total = cumulative.last ?? 1
        let prog  = total > 0 ? min(odometer / total, 1.0) : 0
        let remaining = total - odometer
        let eta = speed > 0 ? remaining / (speed * speedMultiplier) : 0

        var waitingAt: TrafficControlKind?
        if waitRemaining > 0, let idx = waitingStopIndex, trafficStops.indices.contains(idx) {
            waitingAt = trafficStops[idx].kind
        }

        stats = RouteStats(
            speedMps: speed,
            course: bearing,
            odometer: odometer,
            totalDistance: total,
            elapsed: elapsedTime,
            progress: prog,
            eta: eta,
            waitRemaining: max(waitRemaining, 0),
            waitingAt: waitingAt,
            inTrafficJam: jamRemaining > 0,
            jamRemaining: max(jamRemaining, 0),
            showsTrafficInfo: profile.mode == .drive,
            lightsAhead: trafficStops.filter { $0.kind == .signal && $0.odometer > odometer }.count,
            mapDataMissing: !mapDataLoaded && !mapLoading,
            mapLoading: mapLoading && !mapDataLoaded,
            mapStatus: profile.mode == .drive ? mapStatus : ""
        )
    }

    private func segmentIndex(at odo: CLLocationDistance) -> Int {
        guard cumulative.count >= 2 else { return 0 }
        var lo = 0, hi = cumulative.count - 2
        while lo < hi {
            let mid = (lo + hi) / 2
            if cumulative[mid + 1] < odo { lo = mid + 1 } else { hi = mid }
        }
        return lo
    }

    private func maxStepMeters() -> CLLocationDistance {
        // At 1 Hz, max step = max speed in m/s (no teleport jumps)
        return max(profile.maxSpeed * tickInterval, 1)
    }
}

// MARK: - OpenStreetMap road data (speed limits, traffic lights, stop signs)

private enum OSMRoadData {

    struct Result {
        var limits: [CLLocationSpeed?]
        var controls: [TrafficControlNode]
        /// False when no server could deliver the traffic lights (or, outside Drive, the speed limits).
        var loaded = false
        /// Short text for the screen: what happened while loading.
        var status = ""
        /// Lights came from the saved list on the phone, not from a server.
        var fromCache = false
    }

    /// Ways further than this from a segment don't set its speed limit.
    static let maxWayDistance: CLLocationDistance = 25

    /// Traffic lights and stop signs along the route (tiny query, loads fast).
    /// If no server answers, lights saved from earlier drives are used.
    static func fetchLights(for coords: [CLLocationCoordinate2D]) async -> Result {
        let count = max(1, coords.count - 1)
        var result = Result(limits: [CLLocationSpeed?](repeating: nil, count: count), controls: [])
        let line = sampledLine(coords)
        guard coords.count >= 2, !line.isEmpty else {
            result.status = "Route zu kurz"
            return result
        }
        let query = """
        [out:json][timeout:25];
        (
          node(around:20,\(line))[highway=traffic_signals];
          node(around:20,\(line))[highway=stop];
        )->.c;
        .c out;
        way(bn.c)[highway];
        out geom;
        """
        switch await run(query, coords: coords) {
        case .success(let parsed, let host):
            result.controls = parsed.controls
            result.loaded = true
            TrafficLightCache.store(parsed.controls)
            let lights = parsed.controls.filter { $0.kind == .signal }.count
            result.status = "\(lights) Ampeln geladen (\(host))"
        case .failure(let why):
            let saved = TrafficLightCache.nodes(near: coords)
            if !saved.isEmpty {
                result.controls = saved
                result.loaded = true
                result.fromCache = true
                let lights = saved.filter { $0.kind == .signal }.count
                result.status = "\(lights) Ampeln aus dem Speicher (Server gerade nicht erreichbar)"
            } else {
                result.status = "Ampeln: Fehler – \(why)"
            }
        }
        return result
    }

    /// Speed limit for every route segment, or nil if no server answered.
    static func fetchLimits(for coords: [CLLocationCoordinate2D]) async -> [CLLocationSpeed?]? {
        let line = sampledLine(coords)
        guard coords.count >= 2, !line.isEmpty else { return nil }
        let query = """
        [out:json][timeout:25];
        (
          way(around:30,\(line))[highway][maxspeed];
          way(around:30,\(line))[highway]["maxspeed:forward"];
        );
        out geom;
        """
        switch await run(query, coords: coords) {
        case .success(let parsed, _): return parsed.limits
        case .failure: return nil
        }
    }

    private enum RunResult {
        case success(Result, host: String)
        case failure(String)
    }

    /// Sends `query` to the Overpass servers one after another until one gives
    /// real map data. A busy server sometimes answers "OK" with an empty list
    /// and an error remark – that counts as a failure, not as "no lights".
    private static func run(_ query: String, coords: [CLLocationCoordinate2D]) async -> RunResult {
        var errors: [String] = []
        // Two rounds: a busy server often answers fine a few seconds later.
        for round in 0..<2 {
        if round > 0 {
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            errors.removeAll()
        }
        for server in servers {
            guard let url = URL(string: server) else { continue }
            let host = url.host ?? server
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            let encoded = query.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? query
            request.httpBody = Data("data=\(encoded)".utf8)
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            request.setValue("RouteSim/1.0 (iOS location simulator)", forHTTPHeaderField: "User-Agent")
            request.timeoutInterval = 15

            guard let (data, response) = try? await URLSession.shared.data(for: request) else {
                errors.append("\(host): keine Verbindung")
                continue
            }
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard code == 200 else {
                errors.append("\(host): HTTP \(code)")
                continue
            }
            if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let remark = json["remark"] as? String,
               remark.lowercased().contains("error") {
                errors.append("\(host): überlastet")
                continue
            }

            // Parsing and matching can take a moment on long routes: keep it off the main thread.
            let parsed = await Task.detached(priority: .userInitiated) {
                OSMRoadData.parse(data: data, coords: coords)
            }.value
            if let parsed {
                return .success(parsed, host: host)
            }
            // Show the start of what came back, so we can see what the server sent instead.
            let snippet = String(decoding: data.prefix(24), as: UTF8.self)
                .replacingOccurrences(of: "\n", with: " ")
                .trimmingCharacters(in: .whitespaces)
            errors.append("\(host): unlesbar (\(snippet))")
        }
        }
        return .failure(errors.isEmpty ? "kein Server" : errors.joined(separator: ", "))
    }

    private static let servers = [
        "https://overpass-api.de/api/interpreter",
        "https://maps.mail.ru/osm/tools/overpass/api/interpreter",
        "https://overpass.kumi.systems/api/interpreter",
        "https://overpass.private.coffee/api/interpreter",
    ]

    private static func parse(data: Data, coords: [CLLocationCoordinate2D]) -> Result? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let elements = json["elements"] as? [[String: Any]] else { return nil }

        var ways: [(points: [CLLocationCoordinate2D], speed: CLLocationSpeed)] = []
        var controls: [TrafficControlNode] = []
        var controlIndexByNodeID: [Int: Int] = [:]
        // Roads the lights sit on (to tell which direction a light is for).
        var roadsForControls: [(nodeIDs: [Int], points: [CLLocationCoordinate2D], oneway: Int)] = []

        for el in elements {
            guard let tags = el["tags"] as? [String: String] else { continue }
            let type = el["type"] as? String

            if type == "node" {
                guard let lat = el["lat"] as? Double, let lon = el["lon"] as? Double else { continue }
                let coord = CLLocationCoordinate2D(latitude: lat, longitude: lon)
                let kind: TrafficControlKind
                switch tags["highway"] {
                case "traffic_signals": kind = .signal
                case "stop":            kind = .stopSign
                default: continue
                }
                var node = TrafficControlNode(coordinate: coord, kind: kind)
                switch tags["traffic_signals:direction"] ?? tags["direction"] {
                case "forward":  node.directionTag = 1
                case "backward": node.directionTag = -1
                default: break
                }
                if let id = el["id"] as? Int {
                    controlIndexByNodeID[id] = controls.count
                    node.osmID = id
                }
                controls.append(node)
                continue
            }

            if type == "way",
               let nodeIDs = el["nodes"] as? [Int],
               let geom = el["geometry"] as? [[String: Double]],
               geom.count == nodeIDs.count,
               nodeIDs.contains(where: { controlIndexByNodeID[$0] != nil }) {
                let pts = geom.compactMap { d -> CLLocationCoordinate2D? in
                    guard let lat = d["lat"], let lon = d["lon"] else { return nil }
                    return CLLocationCoordinate2D(latitude: lat, longitude: lon)
                }
                if pts.count == nodeIDs.count {
                    roadsForControls.append((nodeIDs, pts, onewayValue(tags)))
                }
            }

            guard let rawSpeed = tags["maxspeed"] ?? tags["maxspeed:forward"],
                  let speed = parseOSMSpeed(rawSpeed),
                  let geom = el["geometry"] as? [[String: Double]] else { continue }
            let pts = geom.compactMap { d -> CLLocationCoordinate2D? in
                guard let lat = d["lat"], let lon = d["lon"] else { return nil }
                return CLLocationCoordinate2D(latitude: lat, longitude: lon)
            }
            if !pts.isEmpty { ways.append((pts, speed)) }
        }

        // Attach each road's direction at the light to that light.
        for road in roadsForControls {
            for (k, id) in road.nodeIDs.enumerated() {
                guard let c = controlIndexByNodeID[id] else { continue }
                let a = road.points[max(k - 1, 0)]
                let b = road.points[min(k + 1, road.points.count - 1)]
                guard a.latitude != b.latitude || a.longitude != b.longitude else { continue }
                controls[c].roads.append((RouteGeometry.bearing(from: a, to: b), road.oneway))
            }
        }

        return Result(limits: matchLimits(ways: ways, coords: coords), controls: controls)
    }

    /// For each route segment, the speed limit of the closest way (via a coarse grid).
    private static func matchLimits(
        ways: [(points: [CLLocationCoordinate2D], speed: CLLocationSpeed)],
        coords: [CLLocationCoordinate2D]
    ) -> [CLLocationSpeed?] {
        let count = max(1, coords.count - 1)
        var limits = [CLLocationSpeed?](repeating: nil, count: count)
        guard !ways.isEmpty, coords.count >= 2 else { return limits }

        let refLat = coords[0].latitude * .pi / 180
        let mPerLat = 110_540.0
        let mPerLon = 111_320.0 * cos(refLat)
        let cell = 50.0   // metres

        struct Key: Hashable { let x: Int; let y: Int }
        func key(_ c: CLLocationCoordinate2D) -> Key {
            Key(x: Int((c.longitude * mPerLon / cell).rounded(.down)),
                y: Int((c.latitude * mPerLat / cell).rounded(.down)))
        }

        var grid: [Key: [(way: Int, point: CLLocationCoordinate2D)]] = [:]
        for (w, way) in ways.enumerated() {
            // Fill in points along long way segments so nearby cells see them.
            for (a, b) in zip(way.points, way.points.dropFirst()) {
                let dx = (b.longitude - a.longitude) * mPerLon
                let dy = (b.latitude - a.latitude) * mPerLat
                let steps = max(1, Int((dx * dx + dy * dy).squareRoot() / 20))
                for s in 0..<steps {
                    let p = RouteGeometry.interpolate(from: a, to: b, fraction: Double(s) / Double(steps))
                    grid[key(p), default: []].append((w, p))
                }
            }
            if let last = way.points.last {
                grid[key(last), default: []].append((w, last))
            }
        }

        for i in 0..<count {
            let mid = RouteGeometry.interpolate(from: coords[i], to: coords[i + 1], fraction: 0.5)
            let k = key(mid)
            var best: (dist: Double, speed: CLLocationSpeed)?
            for dx in -1...1 {
                for dy in -1...1 {
                    guard let bucket = grid[Key(x: k.x + dx, y: k.y + dy)] else { continue }
                    for entry in bucket {
                        let ex = (entry.point.longitude - mid.longitude) * mPerLon
                        let ey = (entry.point.latitude - mid.latitude) * mPerLat
                        let d = (ex * ex + ey * ey).squareRoot()
                        if d < (best?.dist ?? .greatestFiniteMagnitude) {
                            best = (d, ways[entry.way].speed)
                        }
                    }
                }
            }
            if let best, best.dist <= maxWayDistance {
                limits[i] = best.speed
            }
        }
        return limits
    }

    /// Route points about every 30 m (at most ~800), as "lat,lon,lat,lon,…".
    private static func sampledLine(_ coords: [CLLocationCoordinate2D]) -> String {
        guard let first = coords.first else { return "" }
        let cumulative = RouteGeometry.cumulativeDistances(coords)
        let total = cumulative.last ?? 0
        let spacing = max(30, total / 800)

        var picked = [first]
        var nextMark = spacing
        for (i, c) in coords.enumerated() where i > 0 {
            if cumulative[i] >= nextMark {
                picked.append(c)
                nextMark = cumulative[i] + spacing
            }
        }
        if let last = coords.last, let p = picked.last,
           p.latitude != last.latitude || p.longitude != last.longitude {
            picked.append(last)
        }
        return picked
            .map { String(format: "%.6f,%.6f", $0.latitude, $0.longitude) }
            .joined(separator: ",")
    }

    /// 1 = one-way along the drawing direction, -1 = against it, 0 = both ways.
    private static func onewayValue(_ tags: [String: String]) -> Int {
        switch tags["oneway"] {
        case "yes", "true", "1": return 1
        case "-1", "reverse":    return -1
        case "no", "false", "0": return 0
        default: break
        }
        if tags["junction"] == "roundabout" || tags["junction"] == "circular" { return 1 }
        if tags["highway"] == "motorway" || tags["highway"] == "motorway_link" { return 1 }
        return 0
    }

    private static func parseOSMSpeed(_ raw: String) -> CLLocationSpeed? {
        if let kmh = Double(raw) { return kmh / 3.6 }
        if raw.hasSuffix(" mph"), let mph = Double(raw.dropLast(4)) { return mph * 0.44704 }
        let known: [String: CLLocationSpeed] = [
            "DE:urban": 50/3.6, "DE:rural": 100/3.6, "DE:zone30": 30/3.6,
            "RU:urban": 60/3.6, "RU:rural": 90/3.6,
            "US:urban": 25*0.44704, "US:rural": 55*0.44704,
        ]
        return known[raw]
    }
}
