import Foundation
import CoreMotion
import CoreLocation

/// Sensor / location ops:
///   sensor_snapshot   - CMMotionManager (accelerometer, gyroscope, magnetometer, device motion) + CMAltimeter
///   location_snapshot - one CLLocationManager fix
enum SensorOps {

    static func handle(_ op: String, _ params: PAObject) throws -> PAObject {
        switch op {
        case "sensor_snapshot": return SensorSampler.shared.snapshot(params)
        case "location_snapshot": return LocationProvider.shared.snapshot(params)
        default: throw PAAgentError("unknown op: \(op)")
        }
    }
}

final class SensorSampler {

    static let shared = SensorSampler()

    private let motion = CMMotionManager()
    private let altimeter = CMAltimeter()
    private let queue: OperationQueue = {
        let q = OperationQueue()
        q.name = "app.withpic.pixelagent.sensors"
        q.maxConcurrentOperationCount = 1
        return q
    }()
    private let lock = NSLock()

    // accumulators
    private var accel = SampleAccumulator()
    private var gyro = SampleAccumulator()
    private var mag = SampleAccumulator()
    private var motionCount = 0
    private var lastAttitude: (roll: Double, pitch: Double, yaw: Double) = (0, 0, 0)
    private var lastGravity: (x: Double, y: Double, z: Double) = (0, 0, 0)
    private var lastUserAccel: (x: Double, y: Double, z: Double) = (0, 0, 0)
    private var lastRotationRate: (x: Double, y: Double, z: Double) = (0, 0, 0)
    private var baroCount = 0
    private var baroPressureSum = 0.0
    private var baroRelativeAltitude = 0.0
    private var baroLastPressureKPa = 0.0
    private var baroError = ""

    struct SampleAccumulator {
        var count = 0
        var sx = 0.0
        var sy = 0.0
        var sz = 0.0
        var lastX = 0.0
        var lastY = 0.0
        var lastZ = 0.0
        mutating func add(_ x: Double, _ y: Double, _ z: Double) {
            count += 1
            sx += x; sy += y; sz += z
            lastX = x; lastY = y; lastZ = z
        }
        func summary(unit: String) -> PAObject {
            if count == 0 { return ["samples": 0, "unit": unit] }
            let ax = sx / Double(count)
            let ay = sy / Double(count)
            let az = sz / Double(count)
            let magnitude = (ax * ax + ay * ay + az * az).squareRoot()
            return [
                "samples": count,
                "x": PAJSON.round(ax, 4),
                "y": PAJSON.round(ay, 4),
                "z": PAJSON.round(az, 4),
                "magnitude": PAJSON.round(magnitude, 4),
                "last_x": PAJSON.round(lastX, 4),
                "last_y": PAJSON.round(lastY, 4),
                "last_z": PAJSON.round(lastZ, 4),
                "unit": unit
            ]
        }
    }

    private init() {
    }

    private func normalizeSensorName(_ raw: String) -> String {
        switch raw.trimmingCharacters(in: .whitespaces).lowercased() {
        case "accel", "accelerometer": return "accelerometer"
        case "gyro", "gyroscope": return "gyroscope"
        case "mag", "magnet", "magnetometer": return "magnetometer"
        case "motion", "device_motion", "devicemotion": return "device_motion"
        case "baro", "barometer", "pressure", "altimeter": return "barometer"
        default: return raw.lowercased()
        }
    }

    func snapshot(_ params: PAObject) -> PAObject {
        let rawWindow = PAJSON.has(params, "window_ms") ? PAJSON.intValue(params["window_ms"], 600) : PAJSON.intValue(params["timeout_ms"], 600)
        let windowMs = PAHttpUtil.clampInt(rawWindow, 100, 5000)

        var requested: [String] = []
        for item in PAJSON.array(params["sensors"]) {
            let name = normalizeSensorName(PAJSON.stringValue(item))
            if !name.isEmpty { requested.append(name) }
        }
        let wantsAll = requested.isEmpty
        func wants(_ name: String) -> Bool { return wantsAll || requested.contains(name) }

        let accelAvailable = motion.isAccelerometerAvailable
        let gyroAvailable = motion.isGyroAvailable
        let magAvailable = motion.isMagnetometerAvailable
        let motionAvailable = motion.isDeviceMotionAvailable
        let baroAvailable = CMAltimeter.isRelativeAltitudeAvailable()

        lock.lock()
        accel = SampleAccumulator()
        gyro = SampleAccumulator()
        mag = SampleAccumulator()
        motionCount = 0
        baroCount = 0
        baroPressureSum = 0.0
        baroRelativeAltitude = 0.0
        baroLastPressureKPa = 0.0
        baroError = ""
        lock.unlock()

        var started = false
        if accelAvailable && wants("accelerometer") {
            motion.accelerometerUpdateInterval = 0.05
            motion.startAccelerometerUpdates(to: queue) { [weak self] data, _ in
                guard let self = self, let d = data else { return }
                self.lock.lock()
                self.accel.add(d.acceleration.x, d.acceleration.y, d.acceleration.z)
                self.lock.unlock()
            }
            started = true
        }
        if gyroAvailable && wants("gyroscope") {
            motion.gyroUpdateInterval = 0.05
            motion.startGyroUpdates(to: queue) { [weak self] data, _ in
                guard let self = self, let d = data else { return }
                self.lock.lock()
                self.gyro.add(d.rotationRate.x, d.rotationRate.y, d.rotationRate.z)
                self.lock.unlock()
            }
            started = true
        }
        if magAvailable && wants("magnetometer") {
            motion.magnetometerUpdateInterval = 0.05
            motion.startMagnetometerUpdates(to: queue) { [weak self] data, _ in
                guard let self = self, let d = data else { return }
                self.lock.lock()
                self.mag.add(d.magneticField.x, d.magneticField.y, d.magneticField.z)
                self.lock.unlock()
            }
            started = true
        }
        if motionAvailable && wants("device_motion") {
            motion.deviceMotionUpdateInterval = 0.05
            motion.startDeviceMotionUpdates(to: queue) { [weak self] data, _ in
                guard let self = self, let d = data else { return }
                self.lock.lock()
                self.motionCount += 1
                self.lastAttitude = (d.attitude.roll, d.attitude.pitch, d.attitude.yaw)
                self.lastGravity = (d.gravity.x, d.gravity.y, d.gravity.z)
                self.lastUserAccel = (d.userAcceleration.x, d.userAcceleration.y, d.userAcceleration.z)
                self.lastRotationRate = (d.rotationRate.x, d.rotationRate.y, d.rotationRate.z)
                self.lock.unlock()
            }
            started = true
        }
        if baroAvailable && wants("barometer") {
            altimeter.startRelativeAltitudeUpdates(to: queue) { [weak self] data, error in
                guard let self = self else { return }
                self.lock.lock()
                if let error = error {
                    self.baroError = error.localizedDescription
                } else if let d = data {
                    self.baroCount += 1
                    let kpa = d.pressure.doubleValue
                    self.baroLastPressureKPa = kpa
                    self.baroPressureSum += kpa * 10.0 // kPa -> hPa
                    self.baroRelativeAltitude = d.relativeAltitude.doubleValue
                }
                self.lock.unlock()
            }
            started = true
        }

        if started {
            let sem = DispatchSemaphore(value: 0)
            _ = sem.wait(timeout: .now() + .milliseconds(windowMs))
            motion.stopAccelerometerUpdates()
            motion.stopGyroUpdates()
            motion.stopMagnetometerUpdates()
            motion.stopDeviceMotionUpdates()
            altimeter.stopRelativeAltitudeUpdates()
        }

        lock.lock()
        let accelSummary = accel.summary(unit: "g")
        let gyroSummary = gyro.summary(unit: "rad/s")
        let magSummary = mag.summary(unit: "microtesla")
        let mCount = motionCount
        let attitude = lastAttitude
        let gravity = lastGravity
        let userAccel = lastUserAccel
        let rotation = lastRotationRate
        let bCount = baroCount
        let bAvgHpa = bCount > 0 ? baroPressureSum / Double(bCount) : 0.0
        let bLastKPa = baroLastPressureKPa
        let bRelAlt = baroRelativeAltitude
        let bErr = baroError
        lock.unlock()

        var res: PAObject = [
            "ok": true,
            "op": "sensor_snapshot",
            "timestamp_ms": PAHttpUtil.nowMs(),
            "sampling": [
                "window_ms": windowMs,
                "started": started,
                "accelerometer_hz": 20,
                "device_motion_hz": 20
            ],
            "requested": requested
        ]

        var accelObj: PAObject = ["available": accelAvailable]
        for (k, v) in accelSummary { accelObj[k] = v }
        if accelAvailable && PAJSON.intValue(accelSummary["samples"]) == 0 { accelObj["note"] = "no samples within the window" }
        res["accelerometer"] = accelObj

        var gyroObj: PAObject = ["available": gyroAvailable]
        for (k, v) in gyroSummary { gyroObj[k] = v }
        res["gyroscope"] = gyroObj

        var magObj: PAObject = ["available": magAvailable]
        for (k, v) in magSummary { magObj[k] = v }
        res["magnetometer"] = magObj

        res["device_motion"] = [
            "available": motionAvailable,
            "samples": mCount,
            "roll": PAJSON.round(attitude.roll, 4),
            "pitch": PAJSON.round(attitude.pitch, 4),
            "yaw": PAJSON.round(attitude.yaw, 4),
            "gravity": ["x": PAJSON.round(gravity.x, 4), "y": PAJSON.round(gravity.y, 4), "z": PAJSON.round(gravity.z, 4)],
            "user_acceleration": ["x": PAJSON.round(userAccel.x, 4), "y": PAJSON.round(userAccel.y, 4), "z": PAJSON.round(userAccel.z, 4)],
            "rotation_rate": ["x": PAJSON.round(rotation.x, 4), "y": PAJSON.round(rotation.y, 4), "z": PAJSON.round(rotation.z, 4)],
            "unit": "rad, g"
        ]

        var baroObj: PAObject = [
            "available": baroAvailable,
            "samples": bCount,
            "hpa": PAJSON.round(bAvgHpa, 3),
            "last_pressure_kpa": PAJSON.round(bLastKPa, 4),
            "relative_altitude_m": PAJSON.round(bRelAlt, 3),
            "unit": "hPa"
        ]
        if !bErr.isEmpty { baroObj["error"] = bErr }
        res["barometer"] = baroObj

        var availableCount = 0
        var sensors: PAArray = []
        let kinds: [(String, Bool)] = [
            ("accelerometer", accelAvailable), ("gyroscope", gyroAvailable),
            ("magnetometer", magAvailable), ("device_motion", motionAvailable),
            ("barometer", baroAvailable)
        ]
        for (kind, avail) in kinds {
            if avail { availableCount += 1 }
            sensors.append(["kind": kind, "available": avail])
        }
        res["sensors"] = sensors
        res["available_count"] = availableCount
        res["note"] = "CoreMotion sensor values are read in the foreground app only; stock iOS has no public API for ambient light or proximity values."
        return res
    }
}

final class LocationProvider: NSObject, CLLocationManagerDelegate {

    static let shared = LocationProvider()

    private let lock = NSLock()
    private var manager: CLLocationManager?
    private var sem: DispatchSemaphore?
    private var pendingResult: PAObject?
    private var finished = true
    private var requestedAtMs: Int64 = 0

    private override init() {
        super.init()
    }

    private func ensureManager() -> CLLocationManager {
        return runOnMain {
            if let m = self.manager { return m }
            let m = CLLocationManager()
            m.delegate = self
            m.desiredAccuracy = kCLLocationAccuracyNearestTenMeters
            m.distanceFilter = kCLDistanceFilterNone
            self.manager = m
            return m
        }
    }

    private func statusString(_ status: CLAuthorizationStatus) -> String {
        switch status {
        case .authorizedAlways, .authorizedWhenInUse: return "authorized"
        case .denied: return "denied"
        case .restricted: return "restricted"
        case .notDetermined: return "not_determined"
        @unknown default: return "unknown"
        }
    }

    private func complete(_ res: PAObject) {
        lock.lock()
        if finished {
            lock.unlock()
            return
        }
        finished = true
        pendingResult = res
        let s = sem
        lock.unlock()
        s?.signal()
    }

    private func locationResult(_ location: CLLocation) -> PAObject {
        let tsMs = PAHttpUtil.msFromDate(location.timestamp)
        return [
            "ok": true,
            "op": "location_snapshot",
            "permission_granted": true,
            "latitude": PAJSON.round(location.coordinate.latitude, 7),
            "longitude": PAJSON.round(location.coordinate.longitude, 7),
            "altitude": PAJSON.round(location.altitude, 2),
            "horizontal_accuracy": PAJSON.round(location.horizontalAccuracy, 2),
            "vertical_accuracy": PAJSON.round(location.verticalAccuracy, 2),
            "course": PAJSON.round(location.course, 2),
            "speed": PAJSON.round(location.speed, 2),
            "speed_accuracy": PAJSON.round(location.speedAccuracy, 2),
            "timestamp_ms": tsMs,
            "age_ms": max(0, PAHttpUtil.nowMs() - tsMs),
            "provider": "gps"
        ]
    }

    func snapshot(_ params: PAObject) -> PAObject {
        let timeoutMs = PAHttpUtil.clampInt(PAJSON.intValue(params["timeout_ms"], 8000), 1000, 30000)
        let manager = ensureManager()
        let status = manager.authorizationStatus
        let statusName = statusString(status)
        if status == .denied || status == .restricted {
            return [
                "ok": false,
                "op": "location_snapshot",
                "permission_granted": false,
                "status": statusName,
                "error": "location_permission_denied: grant Location permission in the PixelAgent app (Permissions tab)"
            ]
        }
        if status == .notDetermined {
            // Ask the user (iOS shows the system prompt in the foreground app) and wait for the answer.
            let newSem = DispatchSemaphore(value: 0)
            lock.lock()
            sem = newSem
            finished = false
            pendingResult = nil
            requestedAtMs = PAHttpUtil.nowMs()
            lock.unlock()
            runOnMain {
                manager.requestWhenInUseAuthorization()
            }
            let r = newSem.wait(timeout: .now() + .milliseconds(timeoutMs))
            if r == .timedOut {
                lock.lock()
                finished = true
                sem = nil
                lock.unlock()
                return [
                    "ok": false,
                    "op": "location_snapshot",
                    "permission_granted": false,
                    "status": statusName,
                    "error": "location_permission_required: Location permission prompt was not answered within \(timeoutMs) ms (grant Location in the Permissions tab)"
                ]
            }
            lock.lock()
            let early = pendingResult
            pendingResult = nil
            sem = nil
            lock.unlock()
            if let early = early {
                // Either the permission was denied (error result) or a fix already arrived (e.g. cached).
                return early
            }
        }

        let newSem = DispatchSemaphore(value: 0)
        lock.lock()
        sem = newSem
        finished = false
        pendingResult = nil
        requestedAtMs = PAHttpUtil.nowMs()
        lock.unlock()

        runOnMain {
            manager.desiredAccuracy = kCLLocationAccuracyNearestTenMeters
            manager.requestLocation()
        }
        let r = newSem.wait(timeout: .now() + .milliseconds(timeoutMs))
        if r == .timedOut {
            lock.lock()
            finished = true
            pendingResult = nil
            sem = nil
            lock.unlock()
            return [
                "ok": false,
                "op": "location_snapshot",
                "permission_granted": true,
                "status": statusString(manager.authorizationStatus),
                "error": "location_timeout: no location fix within \(timeoutMs) ms"
            ]
        }
        lock.lock()
        let res = pendingResult ?? [:]
        pendingResult = nil
        sem = nil
        lock.unlock()
        return res
    }

    // MARK: CLLocationManagerDelegate (main thread)

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        if status == .authorizedWhenInUse || status == .authorizedAlways {
            // If a snapshot is waiting for authorization, trigger the fix now.
            lock.lock()
            let waiting = !finished
            lock.unlock()
            if waiting {
                manager.requestLocation()
            }
        } else if status == .denied || status == .restricted {
            complete([
                "ok": false,
                "op": "location_snapshot",
                "permission_granted": false,
                "status": statusString(status),
                "error": "location_permission_denied: grant Location permission in the PixelAgent app (Permissions tab)"
            ])
        }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let loc = locations.last else { return }
        complete(locationResult(loc))
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        let ns = error as NSError
        if ns.domain == kCLErrorDomain && ns.code == CLError.denied.rawValue {
            complete([
                "ok": false,
                "op": "location_snapshot",
                "permission_granted": false,
                "status": "denied",
                "error": "location_permission_denied: grant Location permission in the PixelAgent app (Permissions tab)"
            ])
        } else {
            complete([
                "ok": false,
                "op": "location_snapshot",
                "permission_granted": true,
                "status": statusString(manager.authorizationStatus),
                "error": "location_failed: \(error.localizedDescription)"
            ])
        }
    }
}
