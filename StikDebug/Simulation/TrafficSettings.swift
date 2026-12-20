import Foundation
import CoreLocation

// MARK: - Traffic & GPS realism settings
//
// Every slider goes from 0 (nothing) to 1 (a lot). The values are saved between
// app starts. RoutePlayer and LocationSimulator read them directly, so changes
// apply while driving.
//
// Night mode: at night there is hardly any traffic, so jams and queues at
// traffic lights are switched off and lights are red less often.

enum DayNightMode: Int, CaseIterable, Identifiable {
    case day = 0
    case night = 1
    case auto = 2

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .day:   return "Tag"
        case .night: return "Nacht"
        case .auto:  return "Auto"
        }
    }
}

enum TrafficSettingsStore {
    private static let redLightsKey  = "routesim.traffic.redLights"
    private static let queueKey      = "routesim.traffic.queues"
    private static let jamsKey       = "routesim.traffic.jams"
    private static let wobbleKey     = "routesim.traffic.gpsWobble"
    private static let dayNightKey   = "routesim.traffic.dayNight"
    private static let paceKey       = "routesim.traffic.paceVariation"

    /// Night starts at 22:00 and ends at 06:00 in auto mode.
    static let nightStartHour = 22
    static let nightEndHour = 6

    // MARK: Saved slider values (0 = nothing … 1 = a lot)

    /// How often traffic lights are red.
    static var redLights: Double {
        get { value(redLightsKey, default: 0.6) }
        set { UserDefaults.standard.set(clamp(newValue), forKey: redLightsKey) }
    }

    /// How long the queue in front of a red light can be.
    static var queues: Double {
        get { value(queueKey, default: 0.4) }
        set { UserDefaults.standard.set(clamp(newValue), forKey: queueKey) }
    }

    /// How often traffic jams happen (mostly on fast roads).
    static var jams: Double {
        get { value(jamsKey, default: 0.3) }
        set { UserDefaults.standard.set(clamp(newValue), forKey: jamsKey) }
    }

    /// How much the GPS position drifts while standing still.
    static var gpsWobble: Double {
        get { value(wobbleKey, default: 0.5) }
        set { UserDefaults.standard.set(clamp(newValue), forKey: wobbleKey) }
    }

    /// How often and how much the car briefly drives a bit slower than the chosen
    /// speed (like a real driver taking the foot off the gas now and then).
    static var paceVariation: Double {
        get { value(paceKey, default: 0.5) }
        set { UserDefaults.standard.set(clamp(newValue), forKey: paceKey) }
    }

    static var dayNight: DayNightMode {
        get { DayNightMode(rawValue: UserDefaults.standard.integer(forKey: dayNightKey)) ?? .day }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: dayNightKey) }
    }

    // MARK: Values actually used (night mode applied)

    static var isNightNow: Bool {
        switch dayNight {
        case .day:   return false
        case .night: return true
        case .auto:
            let hour = Calendar.current.component(.hour, from: Date())
            return hour >= nightStartHour || hour < nightEndHour
        }
    }

    /// Chance that a traffic light is red (0 … 0.8).
    static var effectiveRedLightChance: Double {
        let chance = redLights * 0.8
        return isNightNow ? chance * 0.6 : chance
    }

    static var effectiveQueues: Double { isNightNow ? 0 : queues }
    static var effectiveJams: Double { isNightNow ? 0 : jams }

    /// Typical drift radius in metres (0 … 10 m).
    static var wobbleRadius: CLLocationDistance { gpsWobble * 10 }

    // MARK: Helpers

    private static func value(_ key: String, default def: Double) -> Double {
        guard UserDefaults.standard.object(forKey: key) != nil else { return def }
        return clamp(UserDefaults.standard.double(forKey: key))
    }

    private static func clamp(_ v: Double) -> Double { min(max(v, 0), 1) }
}

// MARK: - GPS wobble
//
// A real phone never reports exactly the same spot while lying still: the
// position slowly wanders a few metres around and sometimes drifts further
// away (e.g. inside a building) before coming back. This produces that drift
// as a smooth random walk that is always pulled back to the centre, so the
// point never jumps around wildly.

final class GPSWobble {
    static let shared = GPSWobble()

    /// Current offset from the true point in metres (east, north).
    private var east: Double = 0
    private var north: Double = 0

    /// How strongly the point is pulled back to the centre (per second).
    private let pullBack = 0.04

    private init() {}

    /// Moves the drift forward by `dt` seconds and returns `coordinate` shifted by it.
    /// `strength` 0…1 fades the drift in and out (e.g. while the car is moving).
    func apply(to coordinate: CLLocationCoordinate2D, dt: TimeInterval, strength: Double = 1) -> CLLocationCoordinate2D {
        let radius = TrafficSettingsStore.wobbleRadius
        guard radius > 0.1 else {
            east = 0
            north = 0
            return coordinate
        }

        step(dt: dt, radius: radius)

        let s = min(max(strength, 0), 1)
        let metersPerDegLat = 110_540.0
        let metersPerDegLon = max(111_320.0 * cos(coordinate.latitude * .pi / 180), 1)
        return CLLocationCoordinate2D(
            latitude: coordinate.latitude + north * s / metersPerDegLat,
            longitude: coordinate.longitude + east * s / metersPerDegLon
        )
    }

    func reset() {
        east = 0
        north = 0
    }

    private func step(dt: TimeInterval, radius: Double) {
        let dt = min(max(dt, 0.1), 10)
        // Spread so that the point is usually within about `radius` of the centre.
        let spread = (radius / 2) * (2 * pullBack).squareRoot()
        east += -east * pullBack * dt + spread * dt.squareRoot() * Self.gaussian()
        north += -north * pullBack * dt + spread * dt.squareRoot() * Self.gaussian()

        // Never drift further than 2.5× the radius.
        let distance = (east * east + north * north).squareRoot()
        let maxDistance = radius * 2.5
        if distance > maxDistance {
            east *= maxDistance / distance
            north *= maxDistance / distance
        }
    }

    /// Normally distributed random number (mean 0, standard deviation 1).
    private static func gaussian() -> Double {
        let u1 = Double.random(in: Double.ulpOfOne..<1)
        let u2 = Double.random(in: 0..<1)
        return (-2 * log(u1)).squareRoot() * cos(2 * .pi * u2)
    }
}
