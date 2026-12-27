import Foundation
import IOKit

/// Snapshot of temperature and power readings decoded from `Sm8750Thermal` and `AppleSmartBattery` without root privileges.
public struct Sm8750ThermalReadings: Sendable, Equatable {
    public let cpuPCoreTemps: [Double]
    public let cpuECoreTemps: [Double]
    public let gpuTemps: [Double]
    public let chassisTemps: [Double]
    public let batteryTemps: [Double]
    public let systemPowerW: Double?
    public let sensorCount: Int
    public let pollDurationMs: Double
    public let cpuSpeedLimitPercent: Int?
    public let thermalState: Int?
    public let thermalWarningLevel: Int?
    public let isThrottling: Bool

    public init(
        cpuPCoreTemps: [Double],
        cpuECoreTemps: [Double],
        gpuTemps: [Double],
        chassisTemps: [Double],
        batteryTemps: [Double],
        systemPowerW: Double?,
        sensorCount: Int,
        pollDurationMs: Double,
        cpuSpeedLimitPercent: Int? = nil,
        thermalState: Int? = nil,
        thermalWarningLevel: Int? = nil,
        isThrottling: Bool = false
    ) {
        self.cpuPCoreTemps = cpuPCoreTemps
        self.cpuECoreTemps = cpuECoreTemps
        self.gpuTemps = gpuTemps
        self.chassisTemps = chassisTemps
        self.batteryTemps = batteryTemps
        self.systemPowerW = systemPowerW
        self.sensorCount = sensorCount
        self.pollDurationMs = pollDurationMs
        self.cpuSpeedLimitPercent = cpuSpeedLimitPercent
        self.thermalState = thermalState
        self.thermalWarningLevel = thermalWarningLevel
        self.isThrottling = isThrottling
    }
}

/// Non-root `IORegistry` reader for Snapdragon 8 Elite (`Sm8750Thermal`) macOS ports.
///
/// Reads real-time properties exposed by `org.erhai.driver.Sm8750Thermal` and optional
/// battery temperature / system load power from `AppleSmartBattery`.
public final class Sm8750ThermalSensor: @unchecked Sendable {
    private let lock = NSLock()
    private var thermalService: io_service_t = 0
    private var batteryService: io_service_t = 0

    public init?() {
        let thermal = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("Sm8750Thermal"))
        guard thermal != 0 else { return nil }
        self.thermalService = thermal
        self.batteryService = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
    }

    deinit {
        lock.lock()
        let thermal = thermalService
        let battery = batteryService
        thermalService = 0
        batteryService = 0
        lock.unlock()
        if thermal != 0 { IOObjectRelease(thermal) }
        if battery != 0 { IOObjectRelease(battery) }
    }

    /// Reads current SoC, GPU, chassis, battery temperature, and optional system load power.
    public func read(includeDiagnosticsKeys: Bool = false) -> Sm8750ThermalReadings? {
        lock.lock()
        defer { lock.unlock() }

        guard thermalService != 0 else { return nil }

        guard let props = Self.copyProperties(for: thermalService) else {
            return nil
        }

        var batteryProps: [String: Any]?
        if includeDiagnosticsKeys, batteryService != 0 {
            batteryProps = Self.copyProperties(for: batteryService)
        }

        return Self.parse(
            thermal: props,
            battery: batteryProps,
            includeDiagnosticsKeys: includeDiagnosticsKeys
        )
    }

    /// Pure decoding of `Sm8750Thermal` / `AppleSmartBattery` property dictionaries into validated readings.
    static func parse(
        thermal props: [String: Any],
        battery batteryProps: [String: Any]?,
        includeDiagnosticsKeys: Bool
    ) -> Sm8750ThermalReadings? {
        let start = CFAbsoluteTimeGetCurrent()

        var pCores: [Double] = []
        var eCores: [Double] = []
        var gpus: [Double] = []
        var chassis: [Double] = []
        var batteries: [Double] = []
        var powerW: Double?
        var validCount = 0

        if let cpu0 = Self.readDeciC(props, key: "cpu0-temp-deci-c"), Self.isValidTemperature(cpu0) {
            eCores.append(cpu0)
            validCount += 1
        }
        if let cpu1 = Self.readDeciC(props, key: "cpu1-temp-deci-c"), Self.isValidTemperature(cpu1) {
            pCores.append(cpu1)
            validCount += 1
        } else if let hottest = Self.readDeciC(props, key: "hottest-cpu-deci-c"), Self.isValidTemperature(hottest) {
            pCores.append(hottest)
            validCount += 1
        }
        if let gpu = Self.readDeciC(props, key: "gpu-temp-deci-c"), Self.isValidTemperature(gpu) {
            gpus.append(gpu)
            validCount += 1
        }

        // `skin-mC` is cheap to read and is also needed for the compact telemetry snapshot.
        if let skin = Self.readMilliC(props, key: "skin-mC"), Self.isValidTemperature(skin) {
            chassis.append(skin)
            validCount += 1
        }

        if includeDiagnosticsKeys {
            if let batteryProps {
                if let battC = Self.readCentiC(batteryProps, key: "Temperature"), Self.isValidTemperature(battC) {
                    batteries.append(battC)
                    validCount += 1
                }
                if let telemetry = batteryProps["PowerTelemetryData"] as? [String: Any],
                   let loadMw = Self.readDouble(telemetry["SystemLoad"]),
                   loadMw.isFinite, loadMw >= 0.0, loadMw <= 250_000.0 {
                    powerW = loadMw / 1000.0
                }
            }
        }

        let speedLimit = Self.readInt(props["cpu-speed-limit"])
        let thermalState = Self.readInt(props["thermal-state"])
        let warningLevel = Self.readInt(props["thermal-warning-level"])

        let coolingStateActive = (Self.readInt(props["cpu0-cooling-state"]) ?? 0) > 0
            || (Self.readInt(props["cpu1-cooling-state"]) ?? 0) > 0
            || (Self.readInt(props["gpu-cooling-state"]) ?? 0) > 0

        let cpu0CeilingCapped = Self.isCeilingCapped(
            ceiling: Self.readInt(props["cpu0-ceiling-khz"]),
            maxFreq: Self.readInt(props["cpu0-max-khz"])
        )
        let cpu1CeilingCapped = Self.isCeilingCapped(
            ceiling: Self.readInt(props["cpu1-ceiling-khz"]),
            maxFreq: Self.readInt(props["cpu1-max-khz"])
        )

        let cpu0HardwareThrottled = Self.isHardwareFreqThrottled(
            tempC: eCores.max(),
            demandKHz: Self.readInt(props["cpu0-demand-khz"]),
            currentKHz: Self.readInt(props["cpu0-current-khz"])
        )
        let cpu1HardwareThrottled = Self.isHardwareFreqThrottled(
            tempC: pCores.max(),
            demandKHz: Self.readInt(props["cpu1-demand-khz"]),
            currentKHz: Self.readInt(props["cpu1-current-khz"])
        )

        let isThrottling = (speedLimit ?? 100) < 100
            || (warningLevel ?? 0) > 0
            || (thermalState ?? 0) > 0
            || coolingStateActive
            || cpu0CeilingCapped
            || cpu1CeilingCapped
            || cpu0HardwareThrottled
            || cpu1HardwareThrottled

        let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000.0
        guard validCount > 0 else { return nil }

        return Sm8750ThermalReadings(
            cpuPCoreTemps: pCores,
            cpuECoreTemps: eCores,
            gpuTemps: gpus,
            chassisTemps: chassis,
            batteryTemps: batteries,
            systemPowerW: powerW,
            sensorCount: validCount,
            pollDurationMs: elapsedMs,
            cpuSpeedLimitPercent: speedLimit,
            thermalState: thermalState,
            thermalWarningLevel: warningLevel,
            isThrottling: isThrottling
        )
    }

    private static func copyProperties(for service: io_service_t) -> [String: Any]? {
        var unmanaged: Unmanaged<CFMutableDictionary>?
        let kr = IORegistryEntryCreateCFProperties(service, &unmanaged, kCFAllocatorDefault, 0)
        guard kr == KERN_SUCCESS, let dict = unmanaged?.takeRetainedValue() as? [String: Any] else {
            return nil
        }
        return dict
    }

    private static func readDeciC(_ dict: [String: Any], key: String) -> Double? {
        readDouble(dict[key]).map { $0 / 10.0 }
    }

    private static func readCentiC(_ dict: [String: Any], key: String) -> Double? {
        readDouble(dict[key]).map { $0 / 100.0 }
    }

    private static func readMilliC(_ dict: [String: Any], key: String) -> Double? {
        readDouble(dict[key]).map { $0 / 1000.0 }
    }

    private static func readDouble(_ raw: Any?) -> Double? {
        switch raw {
        case let n as NSNumber:
            return n.doubleValue
        case let d as Double:
            return d
        case let i as Int:
            return Double(i)
        case let u as UInt64:
            return Double(u)
        default:
            return nil
        }
    }

    private static func readInt(_ raw: Any?) -> Int? {
        readDouble(raw).map { Int($0) }
    }

    private static func isValidTemperature(_ temp: Double) -> Bool {
        temp.isFinite && temp > 10.0 && temp < 115.0
    }

    private static func isCeilingCapped(ceiling: Int?, maxFreq: Int?) -> Bool {
        guard let ceiling, let maxFreq, ceiling > 0, maxFreq > 0 else { return false }
        return ceiling < maxFreq
    }

    private static func isHardwareFreqThrottled(tempC: Double?, demandKHz: Int?, currentKHz: Int?) -> Bool {
        guard let tempC, tempC >= 85.0,
              let demandKHz, let currentKHz,
              demandKHz > 0, currentKHz > 0 else {
            return false
        }
        return Double(currentKHz) < Double(demandKHz) * 0.90
    }
}
