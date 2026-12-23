import Foundation

struct Point: Codable { let temperature: Double; let fraction: Double }
// Comfort settings only; sensors and fans are detected (Hardware.swift). Profiles
// from earlier versions also name a model and sensor keys, which are ignored.
struct Config: Codable {
    let baselineRPM: Double
    let fallRPMPerSecond: Double
    let curve: [Point]
    let palmCurve: [Point]
    static func load(_ path: String) throws -> Config {
        let config = try JSONDecoder().decode(Config.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
        guard (1200...2500).contains(config.baselineRPM), (10...100).contains(config.fallRPMPerSecond) else {
            throw CoolerError("Invalid configuration")
        }
        // At most 20 points to a curve, as the editor makes them (FleetCurves.swift): until 2026-12-23 that limit was the
        // editor's alone, and a longer curve from anywhere else was taken.
        for curve in [config.curve, config.palmCurve] {
            guard (2...20).contains(curve.count), curve.last!.fraction == 1,
                  curve.allSatisfy({ $0.temperature.isFinite && (10...90).contains($0.temperature) && (0...1).contains($0.fraction) }) else { throw CoolerError("Invalid curve") }
            for (a,b) in zip(curve, curve.dropFirst()) {
                guard b.temperature > a.temperature, b.fraction >= a.fraction else { throw CoolerError("Curve must increase monotonically") }
            }
        }
        return config
    }
}
struct Frame: Codable {
    var cpu: Double?
    var gpu: Double?
    var palm: Double?
    var conflict: Bool?
    var lidClosed: Bool?  // shut and putting the Mac to sleep, so false in clamshell mode; nil on Macs without a lid
    var elapsed: Double?
    var maxRPM: [Double]?
    var minRPM: [Double]?
    var failFan: Int?
    var error: String?
}
struct Decision: Codable {
    var time: String?
    var pid: Int32?
    var mode: String
    var reason: String
    var cpu: Double?
    var gpu: Double?
    var palm: Double?
    var targets: [Double] = []
    var restoredFans: [Int] = []
}

// The real device and replay CLI share the complete decision + write transaction.
final class Controller {
    let config: Config
    let fans: Int
    private var previous: [Double]?
    private var healthy = 3
    var ownsFans = false
    init(_ config: Config, fans: Int) { self.config = config; self.fans = fans }
    func fraction(_ temperature: Double, _ curve: [Point]) -> Double {
        if temperature <= curve[0].temperature { return curve[0].fraction }
        for (a,b) in zip(curve, curve.dropFirst()) where temperature <= b.temperature {
            return a.fraction + (b.fraction-a.fraction) * (temperature-a.temperature) / (b.temperature-a.temperature)
        }
        return curve.last!.fraction
    }
    func step(_ frame: Frame, write: (Int, Double) throws -> Void, restore: () throws -> Void) throws -> Decision {
        var result = Decision(mode: "automatic", reason: "", cpu: frame.cpu, gpu: frame.gpu, palm: frame.palm)
        let maxima = frame.maxRPM ?? [8400,9072], minima = frame.minRPM ?? [2000,2000]
        let dt = frame.elapsed ?? 2
        do {
            if let error = frame.error { throw CoolerError(error) }
            guard frame.conflict != true else { throw CoolerError("Another fan controller is running") }
            // macOS stops the fans of a sleeping Mac, so a lid that sleeps it hands them back until it opens.
            guard frame.lidClosed != true else { throw CoolerError("Lid closed; macOS controls the fans") }
            guard dt > 0, dt <= 10 else { throw CoolerError("Resuming after a gap; collecting fresh samples") }
            // No palm reading means a Mac without palm sensors; a failed palm read arrives as frame.error.
            guard let cpu = frame.cpu, let gpu = frame.gpu,
                  ([cpu, gpu] + [frame.palm].compactMap { $0 }).allSatisfy({ $0.isFinite && (5...125).contains($0) }) else { throw CoolerError("Missing or invalid temperature") }
            guard maxima.count == fans, minima.count == fans,
                  zip(minima,maxima).allSatisfy({ $0.isFinite && $1.isFinite && $0 >= 1000 && $1 <= 10000 && $1 > max($0,config.baselineRPM) }) else {
                throw CoolerError("Invalid fan limits")
            }
            healthy += 1
            guard healthy >= 3 else { result.reason = "Waiting for three healthy samples"; return result }
            let demand = max(fraction(cpu,config.curve), fraction(gpu,config.curve), frame.palm.map { fraction($0,config.palmCurve) } ?? 0)
            let targets = zip(minima,maxima).enumerated().map { i, bounds -> Double in
                let floor = max(bounds.0,config.baselineRPM)
                let requested = floor + (bounds.1-floor)*demand
                return max(requested, (previous?[i] ?? requested) - config.fallRPMPerSecond*dt).rounded()
            }
            // Mark ownership before the first write, including partial-write failures.
            ownsFans = true
            for (id,target) in targets.enumerated() { try write(id,target) }
            previous = targets
            result.mode = "custom"; result.reason = "Cooling curve active"; result.targets = targets
            return result
        } catch {
            healthy = 0; previous = nil
            result.reason = String(describing: error)
            if ownsFans {
                try restore()
                ownsFans = false
                result.restoredFans = Array(0..<fans)
            }
            return result
        }
    }
}

func readFrame(_ smc: SMC, _ hardware: Hardware) -> Frame {
    func hottest(_ keys: [String]) throws -> Double {
        let values = try keys.map { try smc.value($0) }
        guard values.allSatisfy({ (5...125).contains($0) }) else { throw CoolerError("Invalid sensor reading") }
        return values.max()!
    }
    do {
        let fans = 0..<hardware.fans
        return Frame(cpu: try hottest(hardware.cpu), gpu: try hottest(hardware.gpu),
                     palm: hardware.palm.isEmpty ? nil : try hottest(hardware.palm),
                     maxRPM: try fans.map { try smc.value("F\($0)Mx") }, minRPM: try fans.map { try smc.value("F\($0)Mn") })
    } catch { return Frame(error: String(describing: error)) }
}
