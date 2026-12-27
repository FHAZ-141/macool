import XCTest
@testable import MacoolCore

final class Sm8750SensorTests: XCTestCase {

    // MARK: - 1. parse() unit conversion & always-read skin temperature

    func testParseUnitConversionsAndSkinAlwaysRead() throws {
        let thermal: [String: Any] = [
            "cpu0-temp-deci-c": 552,
            "cpu1-temp-deci-c": 700,
            "gpu-temp-deci-c": 650,
            "skin-mC": 43891,
            "cpu-speed-limit": 100,
            "thermal-state": 0,
            "thermal-warning-level": 0
        ]
        let battery: [String: Any] = [
            "Temperature": 3500,
            "PowerTelemetryData": ["SystemLoad": 17977]
        ]

        let readings = try XCTUnwrap(
            Sm8750ThermalSensor.parse(
                thermal: thermal,
                battery: battery,
                includeDiagnosticsKeys: true
            )
        )

        XCTAssertEqual(readings.cpuECoreTemps, [55.2])
        XCTAssertEqual(readings.cpuPCoreTemps, [70.0])
        XCTAssertEqual(readings.gpuTemps, [65.0])
        XCTAssertEqual(readings.chassisTemps, [43.891])
        XCTAssertEqual(readings.batteryTemps, [35.0])
        XCTAssertEqual(try XCTUnwrap(readings.systemPowerW), 17.977, accuracy: 0.0001)
        XCTAssertEqual(readings.sensorCount, 5)
        XCTAssertEqual(readings.cpuSpeedLimitPercent, 100)
        XCTAssertEqual(readings.thermalState, 0)
        XCTAssertEqual(readings.thermalWarningLevel, 0)
        XCTAssertFalse(readings.isThrottling)

        // `skin-mC` must be read even when diagnostics-only keys are disabled.
        let compact = try XCTUnwrap(
            Sm8750ThermalSensor.parse(
                thermal: thermal,
                battery: battery,
                includeDiagnosticsKeys: false
            )
        )
        XCTAssertEqual(compact.chassisTemps, [43.891])
        XCTAssertTrue(compact.batteryTemps.isEmpty)
        XCTAssertNil(compact.systemPowerW)
        XCTAssertEqual(compact.sensorCount, 4)
    }

    // MARK: - 2. cpu1 fallback to hottest-cpu

    func testMissingCPU1FallsBackToHottestCPU() throws {
        let thermal: [String: Any] = [
            "cpu0-temp-deci-c": 500,
            "gpu-temp-deci-c": 600,
            "hottest-cpu-deci-c": 777,
            "skin-mC": 40000
        ]

        let readings = try XCTUnwrap(
            Sm8750ThermalSensor.parse(
                thermal: thermal,
                battery: nil,
                includeDiagnosticsKeys: false
            )
        )

        XCTAssertEqual(readings.cpuPCoreTemps, [77.7])
        XCTAssertEqual(readings.cpuECoreTemps, [50.0])
        XCTAssertEqual(readings.gpuTemps, [60.0])
        XCTAssertEqual(readings.sensorCount, 4)

        // An invalid cpu1 reading should also fall back.
        var invalidCPU1 = thermal
        invalidCPU1["cpu1-temp-deci-c"] = 2000
        let fallback = try XCTUnwrap(
            Sm8750ThermalSensor.parse(
                thermal: invalidCPU1,
                battery: nil,
                includeDiagnosticsKeys: false
            )
        )
        XCTAssertEqual(fallback.cpuPCoreTemps, [77.7])
    }

    // MARK: - 3. Invalid values filtered & sensorCount accurate

    func testInvalidTemperaturesAreFilteredAndAllInvalidReturnsNil() throws {
        let partial: [String: Any] = [
            "cpu0-temp-deci-c": 552,
            "cpu1-temp-deci-c": 2000,
            "hottest-cpu-deci-c": 2000,
            "gpu-temp-deci-c": 0,
            "skin-mC": 43891
        ]

        let readings = try XCTUnwrap(
            Sm8750ThermalSensor.parse(
                thermal: partial,
                battery: nil,
                includeDiagnosticsKeys: false
            )
        )

        XCTAssertEqual(readings.cpuECoreTemps, [55.2])
        XCTAssertTrue(readings.cpuPCoreTemps.isEmpty)
        XCTAssertTrue(readings.gpuTemps.isEmpty)
        XCTAssertEqual(readings.chassisTemps, [43.891])
        XCTAssertEqual(readings.sensorCount, 2)

        let allInvalid: [String: Any] = [
            "cpu0-temp-deci-c": 0,
            "cpu1-temp-deci-c": -220,
            "hottest-cpu-deci-c": 2000,
            "gpu-temp-deci-c": 2000,
            "skin-mC": 5000
        ]

        XCTAssertNil(
            Sm8750ThermalSensor.parse(
                thermal: allInvalid,
                battery: nil,
                includeDiagnosticsKeys: false
            )
        )
    }

    // MARK: - 4. isThrottling detection

    func testIsThrottlingDetection() throws {
        func parse(speed: Int, warning: Int, state: Int) throws -> Sm8750ThermalReadings {
            try XCTUnwrap(
                Sm8750ThermalSensor.parse(
                    thermal: [
                        "cpu0-temp-deci-c": 552,
                        "cpu-speed-limit": speed,
                        "thermal-warning-level": warning,
                        "thermal-state": state
                    ],
                    battery: nil,
                    includeDiagnosticsKeys: false
                )
            )
        }

        let limited = try parse(speed: 80, warning: 0, state: 0)
        XCTAssertEqual(limited.cpuSpeedLimitPercent, 80)
        XCTAssertTrue(limited.isThrottling)

        let normal = try parse(speed: 100, warning: 0, state: 0)
        XCTAssertFalse(normal.isThrottling)

        XCTAssertTrue(try parse(speed: 100, warning: 1, state: 0).isThrottling)
        XCTAssertTrue(try parse(speed: 100, warning: 0, state: 1).isThrottling)
    }

    func testCoolingStateCeilingAndHardwareFreqThrottleDetection() throws {
        let base: [String: Any] = [
            "cpu0-temp-deci-c": 550,
            "cpu1-temp-deci-c": 600,
            "cpu-speed-limit": 100,
            "thermal-warning-level": 0,
            "thermal-state": 0,
            "cpu0-max-khz": 3_532_800,
            "cpu0-ceiling-khz": 3_532_800,
            "cpu1-max-khz": 4_320_000,
            "cpu1-ceiling-khz": 4_320_000
        ]

        // Baseline: not throttling.
        XCTAssertFalse(try XCTUnwrap(Sm8750ThermalSensor.parse(thermal: base, battery: nil, includeDiagnosticsKeys: false)).isThrottling)

        // Driver cooling state > 0 triggers throttling.
        var cooling = base
        cooling["cpu1-cooling-state"] = 1
        XCTAssertTrue(try XCTUnwrap(Sm8750ThermalSensor.parse(thermal: cooling, battery: nil, includeDiagnosticsKeys: false)).isThrottling)

        // Driver ceiling < max triggers throttling.
        var capped = base
        capped["cpu1-ceiling-khz"] = 3_513_600
        XCTAssertTrue(try XCTUnwrap(Sm8750ThermalSensor.parse(thermal: capped, battery: nil, includeDiagnosticsKeys: false)).isThrottling)

        // Hardware/firmware implicit throttling: hot (>= 85C) + current < 90% of demand.
        var hwHot = base
        hwHot["cpu1-temp-deci-c"] = 1030
        hwHot["cpu1-demand-khz"] = 4_320_000
        hwHot["cpu1-current-khz"] = 3_513_600
        XCTAssertTrue(try XCTUnwrap(Sm8750ThermalSensor.parse(thermal: hwHot, battery: nil, includeDiagnosticsKeys: false)).isThrottling)

        // Cool (< 85C) with transient current < demand must NOT false-trigger.
        var hwCool = hwHot
        hwCool["cpu1-temp-deci-c"] = 600
        XCTAssertFalse(try XCTUnwrap(Sm8750ThermalSensor.parse(thermal: hwCool, battery: nil, includeDiagnosticsKeys: false)).isThrottling)
    }

    // MARK: - 5. .tablet metric selection

    func testTabletMetricSelectsMaxOfGPUAndECoreMean() {
        XCTAssertEqual(
            ThermalMetricMode.tablet.selectTemperature(
                cpuPeakC: 104,
                gpuPeakC: 78,
                cpuECoreMeanC: 75
            ),
            78.0,
            accuracy: 0.001
        )
        XCTAssertEqual(ThermalMetricMode.tablet.shortName, "平板模式")
        XCTAssertTrue(ThermalMetricMode.tablet.displayName.contains("平板持续负载"))
        XCTAssertTrue(ThermalMetricMode.allCases.contains(.tablet))
    }

    // MARK: - 6. Throttle-aware proactive stage bump

    func testThrottleAwareProactiveBumpSpacingBlockAndFanLimit() {
        let controller = CoolingController(initialMode: .auto)
        let t0 = Date(timeIntervalSince1970: 6_000_000)

        func input(plate: Double = 28.0, fanLimit: Int = 8) -> ControllerInput {
            ControllerInput(
                socEmaC: 45.0,
                plateTempC: plate,
                fanLimit: fanLimit,
                systemThrottleActive: true
            )
        }

        // First tick engages idle resting stage .s0 (throttle bump only starts from resting stage).
        var out = controller.step(input: input(), now: t0)
        XCTAssertEqual(out.stage, .s0)

        // Immediate bump to .s1 on the next tick despite temperature being far below thresholds.
        out = controller.step(input: input(), now: t0.addingTimeInterval(2))
        XCTAssertEqual(out.stage, .s1)
        XCTAssertEqual(out.targetGear, 1)
        XCTAssertEqual(out.statusSummary, "系统降频 · 主动升档 -> \(CoolingStage.s1.displayName)")

        // Less than 10 seconds after the previous bump: must hold .s1.
        out = controller.step(input: input(), now: t0.addingTimeInterval(6))
        XCTAssertEqual(out.stage, .s1)

        // 10 seconds after the previous bump: bump to .s2.
        out = controller.step(input: input(), now: t0.addingTimeInterval(12))
        XCTAssertEqual(out.stage, .s2)

        // Condensation caution band (floor 21°C + caution 2.5°C) sets blockStepUp: no bump at t+24.
        out = controller.step(input: input(plate: 22.0), now: t0.addingTimeInterval(24))
        XCTAssertEqual(out.dewPointEvaluation.zone, .caution)
        XCTAssertTrue(out.dewPointEvaluation.blockStepUp)
        XCTAssertEqual(out.stage, .s2)

        // Once the plate is back in the normal zone (> 23.5°C), the next 10s window allows .s3.
        out = controller.step(input: input(), now: t0.addingTimeInterval(26))
        XCTAssertEqual(out.stage, .s3)
        XCTAssertEqual(out.statusSummary, "系统降频 · 主动升档 -> \(CoolingStage.s3.displayName)")

        // fanLimit=2 caps auto stages at .s2; throttle bumps must never exceed it.
        let capped = CoolingController(initialMode: .auto)
        out = capped.step(input: input(fanLimit: 2), now: t0)
        XCTAssertEqual(out.stage, .s0)
        out = capped.step(input: input(fanLimit: 2), now: t0.addingTimeInterval(2))
        XCTAssertEqual(out.stage, .s1)
        out = capped.step(input: input(fanLimit: 2), now: t0.addingTimeInterval(12))
        XCTAssertEqual(out.stage, .s2)
        out = capped.step(input: input(fanLimit: 2), now: t0.addingTimeInterval(24))
        XCTAssertEqual(out.stage, .s2)
        XCTAssertEqual(out.targetGear, 2)
    }
}
