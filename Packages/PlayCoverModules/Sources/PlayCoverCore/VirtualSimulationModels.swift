import Foundation

public enum VirtualLocationCoordSystem: String, Codable, CaseIterable, Sendable {
    case wgs84
    case gcj02

    public init(rawSetting: String?) {
        let normalized = (rawSetting ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        switch normalized {
        case "gcj02", "gcj-02":
            self = .gcj02
        default:
            self = .wgs84
        }
    }
}

public struct VirtualLocationPreset: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public var name: String
    /// Canonical WGS-84 latitude in degrees.
    public var latitude: Double
    /// Canonical WGS-84 longitude in degrees.
    public var longitude: Double
    public var altitude: Double
    public var coordSystem: VirtualLocationCoordSystem

    public init(
        id: UUID = UUID(),
        name: String,
        latitude: Double,
        longitude: Double,
        altitude: Double = 15.0,
        coordSystem: VirtualLocationCoordSystem = .wgs84
    ) {
        self.id = id
        self.name = name
        self.latitude = latitude
        self.longitude = longitude
        self.altitude = altitude
        self.coordSystem = coordSystem
    }

    public static let builtInPresets: [VirtualLocationPreset] = [
        VirtualLocationPreset(
            id: UUID(uuidString: "9C02F101-7D24-4A10-9F01-000000000001") ?? UUID(),
            name: "Beijing",
            latitude: 39.907500,
            longitude: 116.391200,
            altitude: 44.0
        ),
        VirtualLocationPreset(
            id: UUID(uuidString: "9C02F101-7D24-4A10-9F01-000000000002") ?? UUID(),
            name: "Shanghai",
            latitude: 31.239700,
            longitude: 121.499800,
            altitude: 12.0
        ),
        VirtualLocationPreset(
            id: UUID(uuidString: "9C02F101-7D24-4A10-9F01-000000000003") ?? UUID(),
            name: "Guangzhou",
            latitude: 23.129100,
            longitude: 113.264400,
            altitude: 21.0
        ),
        VirtualLocationPreset(
            id: UUID(uuidString: "9C02F101-7D24-4A10-9F01-000000000004") ?? UUID(),
            name: "Tokyo",
            latitude: 35.681236,
            longitude: 139.767125,
            altitude: 25.0
        ),
        VirtualLocationPreset(
            id: UUID(uuidString: "9C02F101-7D24-4A10-9F01-000000000005") ?? UUID(),
            name: "San Francisco",
            latitude: 37.334606,
            longitude: -122.009102,
            altitude: 15.0
        ),
        VirtualLocationPreset(
            id: UUID(uuidString: "9C02F101-7D24-4A10-9F01-000000000006") ?? UUID(),
            name: "London",
            latitude: 51.500729,
            longitude: -0.124625,
            altitude: 11.0
        )
    ]
}

public enum CoordinateConverter {
    private static let earthAxisA = 6_378_245.0
    private static let earthEccentricitySq = 0.00669342162296594323

    public static func isOutOfChina(latitude: Double, longitude: Double) -> Bool {
        longitude < 72.004 || longitude > 137.8347 || latitude < 0.8293 || latitude > 55.8271
    }

    public static func wgs84ToGcj02(
        latitude: Double,
        longitude: Double
    ) -> (latitude: Double, longitude: Double) {
        if isOutOfChina(latitude: latitude, longitude: longitude) {
            return (latitude, longitude)
        }
        let delta = gcj02Delta(latitude: latitude, longitude: longitude)
        return (latitude + delta.dLat, longitude + delta.dLon)
    }

    public static func gcj02ToWgs84(
        latitude: Double,
        longitude: Double
    ) -> (latitude: Double, longitude: Double) {
        if isOutOfChina(latitude: latitude, longitude: longitude) {
            return (latitude, longitude)
        }
        var wgsLat = latitude
        var wgsLon = longitude
        for _ in 0..<6 {
            let projected = wgs84ToGcj02(latitude: wgsLat, longitude: wgsLon)
            let errLat = projected.latitude - latitude
            let errLon = projected.longitude - longitude
            wgsLat -= errLat
            wgsLon -= errLon
            if abs(errLat) < 1e-7 && abs(errLon) < 1e-7 {
                break
            }
        }
        return (wgsLat, wgsLon)
    }

    public static func clamp(latitude: Double, longitude: Double) -> (latitude: Double, longitude: Double) {
        let clampedLat = min(90.0, max(-90.0, latitude))
        var clampedLon = longitude.truncatingRemainder(dividingBy: 360.0)
        if clampedLon > 180.0 {
            clampedLon -= 360.0
        } else if clampedLon < -180.0 {
            clampedLon += 360.0
        }
        return (clampedLat, clampedLon)
    }

    private static func gcj02Delta(latitude: Double, longitude: Double) -> (dLat: Double, dLon: Double) {
        let latOffset = latitude - 35.0
        let lonOffset = longitude - 105.0
        var dLat = transformLat(x: lonOffset, y: latOffset)
        var dLon = transformLon(x: lonOffset, y: latOffset)
        let radLat = latitude / 180.0 * Double.pi
        let sinLat = sin(radLat)
        let magic = 1.0 - earthEccentricitySq * sinLat * sinLat
        let sqrtMagic = sqrt(magic)
        dLat = (dLat * 180.0) / ((earthAxisA * (1.0 - earthEccentricitySq)) / (magic * sqrtMagic) * Double.pi)
        dLon = (dLon * 180.0) / (earthAxisA / sqrtMagic * cos(radLat) * Double.pi)
        return (dLat, dLon)
    }

    private static func transformLat(x: Double, y: Double) -> Double {
        var ret = -100.0 + 2.0 * x + 3.0 * y + 0.2 * y * y + 0.1 * x * y + 0.2 * sqrt(abs(x))
        ret += (20.0 * sin(6.0 * x * Double.pi) + 20.0 * sin(2.0 * x * Double.pi)) * 2.0 / 3.0
        ret += (20.0 * sin(y * Double.pi) + 40.0 * sin(y / 3.0 * Double.pi)) * 2.0 / 3.0
        ret += (160.0 * sin(y / 12.0 * Double.pi) + 320.0 * sin(y * Double.pi / 30.0)) * 2.0 / 3.0
        return ret
    }

    private static func transformLon(x: Double, y: Double) -> Double {
        var ret = 300.0 + x + 2.0 * y + 0.1 * x * x + 0.1 * x * y + 0.1 * sqrt(abs(x))
        ret += (20.0 * sin(6.0 * x * Double.pi) + 20.0 * sin(2.0 * x * Double.pi)) * 2.0 / 3.0
        ret += (20.0 * sin(x * Double.pi) + 40.0 * sin(x / 3.0 * Double.pi)) * 2.0 / 3.0
        ret += (150.0 * sin(x / 12.0 * Double.pi) + 300.0 * sin(x / 30.0 * Double.pi)) * 2.0 / 3.0
        return ret
    }
}

public enum VirtualCameraSourceType: String, Codable, CaseIterable, Sendable {
    case image
    case qrText
    case video

    public init(rawSetting: String?) {
        let normalized = (rawSetting ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        switch normalized {
        case "qrtext":
            self = .qrText
        case "video":
            self = .video
        default:
            self = .image
        }
    }
}

public enum VirtualCameraPositionScope: String, Codable, CaseIterable, Sendable {
    case both
    case back
    case front

    public init(rawSetting: String?) {
        let normalized = (rawSetting ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        switch normalized {
        case "back":
            self = .back
        case "front":
            self = .front
        default:
            self = .both
        }
    }
}
