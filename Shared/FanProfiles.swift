import Foundation

// Cooler's fan profiles. The helper builds this file too: a fan command names a profile, and the
// curve it stands for is the one here, so the apps and the helpers cannot disagree about it.

/// One of Cooler's fan profiles: the speed the fans idle at, then fan demand (0 to 1 of the range
/// above that) against the chip's temperature and the palm rest's.
struct FanProfile: Equatable {
    var name: String; var baseline: Int; var chip: [[Double]]; var palm: [[Double]]

    /// What Cooler's `apply-profile curve` reads. Numbers as JSON writes them, whatever the Mac's region: formatted for
    /// it, a temperature took the region's decimal mark and digits ("47,5", Arabic digits), which Cooler can't read.
    var edit: String {
        func degrees(_ value: Double) -> String { value == value.rounded() && abs(value) < 1e6 ? String(Int(value)) : String(value) }
        func points(_ curve: [[Double]]) -> String {
            "[" + curve.map { "{\"temperature\":\(degrees($0[0])),\"fraction\":\($0[1])}" }.joined(separator: ",") + "]"
        }
        return "{\"baselineRPM\":\(baseline),\"curve\":\(points(chip)),\"palmCurve\":\(points(palm))}"
    }
}

let fanProfiles = [
    FanProfile(name: "Quiet", baseline: 1200, chip: [[50, 0], [60, 0.05], [70, 0.2], [80, 0.5], [90, 1]], palm: [[32, 0], [35, 0.1], [38, 0.35], [40, 1]]),
    FanProfile(name: "Balanced", baseline: 1500, chip: [[45, 0], [55, 0.05], [65, 0.2], [75, 0.5], [85, 0.8], [90, 1]], palm: [[31, 0], [34, 0.15], [37, 0.4], [40, 1]]),
    FanProfile(name: "Cooler", baseline: 1800, chip: [[45, 0], [55, 0.1], [65, 0.3], [75, 0.65], [85, 1]], palm: [[30, 0], [33, 0.2], [36, 0.5], [40, 1]]),
    FanProfile(name: "Max Cooling", baseline: 1800, chip: [[10, 1], [90, 1]], palm: [[10, 1], [90, 1]]),
]

/// A profile's name as a fan command spells it: "Max Cooling" is "/fans/max-cooling".
func fanPath(_ name: String) -> String { name.lowercased().replacingOccurrences(of: " ", with: "-") }
