import Foundation
import OSLog

/// Buffered, daily-rotated CSV telemetry logger.
///
/// Rows are buffered in memory and flushed to `~/Library/Application Support/Macool/telemetry/telemetry-YYYY-MM-DD.csv`
/// every 30 rows or 60 seconds (whichever comes first) to avoid writing to disk on every 2-second control tick.
final class TelemetryLogger {
    static let shared = TelemetryLogger()

    static let loggingEnabledDefaultsKey = "macool.v8.telemetryLoggingEnabled"
    static let rowFlushThreshold = 30
    static let timeFlushInterval: TimeInterval = 60
    static let retentionDays = 7

    private static let logger = Logger(subsystem: "io.github.ximmmi.macool", category: "telemetry")
    private static let csvHeader = "timestamp,metric_ema_c,metric_raw_c,cpu_p_c,cpu_e_c,gpu_c,skin_c,battery_c,system_w,throttling,plate_c,floor_c,stage,gear,cooler_w,rpm,source"

    /// Directory holding all daily telemetry CSV files.
    static var directoryURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
                .appendingPathComponent("Library/Application Support", isDirectory: true)
        return base
            .appendingPathComponent("Macool", isDirectory: true)
            .appendingPathComponent("telemetry", isDirectory: true)
    }

    private let fileManager = FileManager.default
    private let queue: DispatchQueue
    private let queueKey = DispatchSpecificKey<Bool>()
    private let isoFormatter: ISO8601DateFormatter
    private let dayFormatter: DateFormatter
    private var buffer: [TelemetryRecord] = []
    private var lastFlushAt = Date()

    private init() {
        queue = DispatchQueue(label: "io.github.ximmmi.macool.telemetry", qos: .utility)

        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        iso.timeZone = .current
        isoFormatter = iso

        let day = DateFormatter()
        day.locale = Locale(identifier: "en_US_POSIX")
        day.calendar = Calendar(identifier: .gregorian)
        day.timeZone = .current
        day.dateFormat = "yyyy-MM-dd"
        dayFormatter = day

        queue.setSpecific(key: queueKey, value: true)
        queue.async { [weak self] in
            self?.prepareDirectoryLocked(purgeOldFiles: true)
        }
    }

    /// Queues one telemetry row. Respects `macool.v8.telemetryLoggingEnabled` (default `true`).
    func append(_ record: TelemetryRecord) {
        guard isLoggingEnabled else { return }
        queue.async { [weak self] in
            guard let self else { return }
            self.buffer.append(record)
            let now = Date()
            if self.buffer.count >= Self.rowFlushThreshold
                || now.timeIntervalSince(self.lastFlushAt) >= Self.timeFlushInterval {
                self.flushLocked(now: now)
            }
        }
    }

    /// Synchronously flushes all buffered rows to disk.
    func flush() {
        if DispatchQueue.getSpecific(key: queueKey) == true {
            flushLocked()
        } else {
            queue.sync { self.flushLocked() }
        }
    }

    /// Creates the telemetry directory if needed and returns its URL (used by the "Reveal in Finder" button).
    @discardableResult
    func prepareDirectory() -> URL {
        queue.sync { self.prepareDirectoryLocked(purgeOldFiles: false) }
    }

    private var isLoggingEnabled: Bool {
        let defaults = UserDefaults.standard
        guard defaults.object(forKey: Self.loggingEnabledDefaultsKey) != nil else { return true }
        return defaults.bool(forKey: Self.loggingEnabledDefaultsKey)
    }

    @discardableResult
    private func prepareDirectoryLocked(purgeOldFiles: Bool) -> URL {
        let directory = Self.directoryURL
        do {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
            if purgeOldFiles {
                purgeOldFilesLocked(in: directory)
            }
        } catch {
            Self.logger.error("Failed to prepare telemetry directory: \(error.localizedDescription, privacy: .public)")
        }
        return directory
    }

    private func purgeOldFilesLocked(in directory: URL) {
        guard let files = try? fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }

        let cutoff = Date().addingTimeInterval(-TimeInterval(Self.retentionDays) * 86_400)
        for file in files where file.lastPathComponent.hasPrefix("telemetry-") && file.pathExtension == "csv" {
            let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? nil
            guard let modified, modified < cutoff else { continue }
            do {
                try fileManager.removeItem(at: file)
            } catch {
                Self.logger.error("Failed to remove old telemetry file: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    private func flushLocked(now: Date = Date()) {
        lastFlushAt = now
        guard !buffer.isEmpty else { return }

        let directory = prepareDirectoryLocked(purgeOldFiles: false)
        let grouped = Dictionary(grouping: buffer) { dayFormatter.string(from: $0.timestamp) }
        var failedDays = Set<String>()

        for (day, records) in grouped {
            let fileURL = directory.appendingPathComponent("telemetry-\(day).csv", isDirectory: false)
            let rows = records.map { formatLine($0) + "\n" }.joined()
            do {
                let existingSize = (try? fileManager.attributesOfItem(atPath: fileURL.path))?[.size] as? Int ?? 0
                if !fileManager.fileExists(atPath: fileURL.path) || existingSize == 0 {
                    let contents = Self.csvHeader + "\n" + rows
                    try contents.data(using: .utf8)?.write(to: fileURL, options: .atomic)
                } else {
                    let handle = try FileHandle(forWritingTo: fileURL)
                    defer { try? handle.close() }
                    try handle.seekToEnd()
                    if let data = rows.data(using: .utf8) {
                        try handle.write(contentsOf: data)
                    }
                }
            } catch {
                failedDays.insert(day)
                Self.logger.error("Failed to append telemetry CSV: \(error.localizedDescription, privacy: .public)")
            }
        }

        if failedDays.isEmpty {
            buffer.removeAll(keepingCapacity: true)
        } else {
            // Drop successfully persisted rows and keep only rows whose day failed, so nothing is lost.
            buffer.removeAll { !failedDays.contains(dayFormatter.string(from: $0.timestamp)) }
        }
    }

    private func formatLine(_ record: TelemetryRecord) -> String {
        let fields: [String] = [
            csvField(isoFormatter.string(from: record.timestamp)),
            format(record.metricEmaC, decimals: 2),
            format(record.metricRawC, decimals: 2),
            format(record.cpuPCoreC, decimals: 2),
            format(record.cpuECoreMeanC, decimals: 2),
            format(record.gpuPeakC, decimals: 2),
            format(record.skinC, decimals: 2),
            format(record.batteryC, decimals: 2),
            format(record.systemPowerW, decimals: 3),
            format(record.throttling),
            format(record.plateC, decimals: 1),
            format(record.floorC, decimals: 1),
            csvField(record.stage),
            record.gear.map(String.init) ?? "",
            record.coolerWatts.map(String.init) ?? "",
            record.rpm.map(String.init) ?? "",
            csvField(record.source ?? "")
        ]
        return fields.joined(separator: ",")
    }

    private func format(_ value: Double?, decimals: Int) -> String {
        guard let value, value.isFinite else { return "" }
        return String(format: "%.\(decimals)f", locale: Locale(identifier: "en_US_POSIX"), value)
    }

    private func format(_ value: Bool?) -> String {
        guard let value else { return "" }
        return value ? "1" : "0"
    }

    private func csvField(_ value: String) -> String {
        if value.contains(where: { $0 == "," || $0 == "\"" || $0 == "\n" || $0 == "\r" }) {
            return "\"" + value.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        }
        return value
    }
}

/// One telemetry sample mapped onto the CSV columns.
struct TelemetryRecord: Sendable {
    let timestamp: Date
    let metricEmaC: Double?
    let metricRawC: Double?
    let cpuPCoreC: Double?
    let cpuECoreMeanC: Double?
    let gpuPeakC: Double?
    let skinC: Double?
    let batteryC: Double?
    let systemPowerW: Double?
    let throttling: Bool?
    let plateC: Double?
    let floorC: Double?
    let stage: String
    let gear: Int?
    let coolerWatts: Int?
    let rpm: Int?
    let source: String?
}
