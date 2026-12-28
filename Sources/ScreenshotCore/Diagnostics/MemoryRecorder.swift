import Foundation
import Darwin
import OSLog

/// All state and disk writes are confined to the sampling queue.
public final class MemoryRecorder {
    public struct Activity: Codable {
        public var captures: UInt64 = 0
        public var history = 0, windows = 0, editors = 0, pins = 0, pending = 0
        public var selecting = false, scrolling = false, busy = false
        public var cacheBytes = 0
        public var updated = Date()
        public init() {}
    }

    private struct Reading: Codable {
        let date: Date
        let footprint, peak, resident, heapInUse, heapReserved: UInt64
        let activity: Activity
    }

    private struct Report: Codable {
        let version: String
        let pageBytes: Int
        let samples: [Reading]
        let regions: [String: Pages]
    }

    private struct Pages: Codable {
        var resident = 0, dirty = 0, swapped = 0, regions = 0
    }

    public static let directory = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/ScreenshotApp/Memory", isDirectory: true)
    private let queue = DispatchQueue(label: "ScreenshotApp.memory", qos: .utility)
    private var timer: DispatchSourceTimer?
    private var activity = Activity()
    private var readings = [Reading]()
    private var previousLevel = 0
    private var lastReport: Date?
    private var lastPeak: UInt64 = 0
    private let folder: URL
    private let step: UInt64
    private let logger = Logger(subsystem: "local.codex.ScreenshotApp", category: "Memory")

    public init(folder: URL = MemoryRecorder.directory, step: UInt64 = 512 * 1024 * 1024) {
        self.folder = folder
        self.step = max(1, step)
    }

    public func update(_ value: Activity) {
        queue.async { self.activity = value }
    }

    public func start() {
        queue.async { [self] in
            guard self.timer == nil else { return }
            let source = DispatchSource.makeTimerSource(queue: self.queue)
            source.schedule(deadline: .now(), repeating: .seconds(15), leeway: .seconds(2))
            source.setEventHandler { [weak self] in self?.sample() }
            self.timer = source
            source.resume()
        }
    }

    /// Synchronous entry point for isolated diagnostics checks.
    public func checkNow() { queue.sync { sample() } }

    private func sample() {
        var usage = rusage_info_v4()
        let status = withUnsafeMutablePointer(to: &usage) {
            proc_pid_rusage(getpid(), RUSAGE_INFO_V4,
                UnsafeMutableRawPointer($0).assumingMemoryBound(to: rusage_info_t?.self))
        }
        guard status == 0 else { return }
        var stats = malloc_statistics_t()
        malloc_zone_statistics(nil, &stats)
        let now = Date()
        let row = Reading(date: now, footprint: usage.ri_phys_footprint,
            peak: usage.ri_lifetime_max_phys_footprint, resident: usage.ri_resident_size,
            heapInUse: UInt64(stats.size_in_use), heapReserved: UInt64(stats.size_allocated),
            activity: activity)
        readings.append(row)
        if readings.count > 40 { readings.removeFirst() }
        let level = Int(row.footprint / step)
        let newPeak = row.peak / step > lastPeak / step
        let elapsed = lastReport.map { now.timeIntervalSince($0) } ?? .infinity
        let incident = level > previousLevel || newPeak || (level > 0 && elapsed >= 300)
        guard incident || lastReport == nil || elapsed >= 600 else {
            previousLevel = level
            return
        }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            let report = Report(version: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "test",
                                pageBytes: Int(vm_page_size), samples: readings, regions: Self.regionSummary())
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(report)
            let url = incident ? incidentSlot() : folder.appendingPathComponent("baseline.json")
            try data.write(to: url, options: .atomic)
            if incident {
                let highest = folder.appendingPathComponent("highest.json")
                let decoder = JSONDecoder()
                decoder.dateDecodingStrategy = .iso8601
                let existing = try? highest.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
                var best: UInt64 = 0
                if existing?.isRegularFile == true, existing?.isSymbolicLink == false,
                   (existing?.fileSize ?? 0) < 512 * 1024,
                   let old = try? decoder.decode(Report.self, from: Data(contentsOf: highest)) {
                    best = old.samples.last?.footprint ?? 0
                }
                if row.footprint > best { try data.write(to: highest, options: .atomic) }
            }
            previousLevel = level
            lastPeak = row.peak
            lastReport = now
        } catch {
            logger.error("memory_report_write_failed")
        }
    }

    // Only overwrite our own fixed slots. Preserve previous incidents across restarts.
    private func incidentSlot() -> URL {
        let slots = (0..<12).map { folder.appendingPathComponent("incident-\($0).json") }
        func modified(_ url: URL) -> Date {
            (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
        }
        return slots.min { modified($0) < modified($1) }!
    }

    // Never persist addresses, mapped filenames, window titles, or pixel data.
    private static func regionSummary() -> [String: Pages] {
        var address: mach_vm_address_t = 0
        var depth: natural_t = 0
        var totals = [String: Pages]()
        for _ in 0..<100_000 {
            var size: mach_vm_size_t = 0
            var region = vm_region_submap_info_64()
            var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: region) / MemoryLayout<integer_t>.size)
            let result = withUnsafeMutablePointer(to: &region) { ptr in
                ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                    mach_vm_region_recurse(mach_task_self_, &address, &size, &depth, $0, &count)
                }
            }
            guard result == KERN_SUCCESS, size > 0 else { break }
            if region.is_submap != 0 { depth += 1; continue }
            let tag: String
            switch Int32(region.user_tag) {
            case VM_MEMORY_CGIMAGE: tag = "CGImage"
            case VM_MEMORY_COREIMAGE: tag = "CoreImage"
            case VM_MEMORY_IOSURFACE: tag = "IOSurface"
            case VM_MEMORY_IMAGEIO: tag = "ImageIO"
            case VM_MEMORY_COREGRAPHICS, 54...58: tag = "CoreGraphics"
            case VM_MEMORY_MALLOC, 2...4, 7...9, 11...13: tag = "malloc"
            default: tag = "tag-\(region.user_tag)"
            }
            var pages = totals[tag] ?? Pages()
            pages.regions += 1
            pages.resident += Int(region.pages_resident)
            pages.dirty += Int(region.pages_dirtied)
            pages.swapped += Int(region.pages_swapped_out)
            totals[tag] = pages
            guard address <= UInt64.max - size else { break }
            address += size
        }
        return totals
    }
}
