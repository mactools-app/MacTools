import AppKit
import Darwin
import Foundation

/// One application's measured energy draw over the last sampling window.
struct PowerStatusAppEnergy: Identifiable, Equatable {
    /// Bundle identifier of the owning application; stable across samples.
    let id: String
    let name: String
    let icon: NSImage?
    let watts: Double
}

/// A Sendable energy reading produced by the background sampler. Icons are
/// attached on the main actor after ranking so the sampler never touches
/// AppKit.
struct PowerStatusAppEnergyReading: Sendable, Equatable {
    let id: String
    let name: String
    let watts: Double
}

/// The result of one background sampling pass. `hasMeasurements` is false for
/// the baseline pass so the panel can distinguish loading from a real empty
/// result.
struct PowerStatusAppEnergySample: Sendable, Equatable {
    let readings: [PowerStatusAppEnergyReading]
    let hasMeasurements: Bool
}

/// A point-in-time snapshot of a running application. Passing value types to
/// the sampler keeps `NSRunningApplication` access and icon loading on the main
/// actor.
struct PowerStatusAppIdentity: Sendable, Equatable {
    let pid: Int32
    let bundleID: String
    let name: String
    let isRegular: Bool
}

/// Pure conversion and ranking helpers, kept separate from the sampling code so
/// the energy math can be verified without touching live processes.
enum PowerStatusAppEnergyMath {
    /// Below this many watts the reading is sampling noise rather than a
    /// meaningful share of the system draw.
    static let minimumReportedWatts = 0.02

    /// Converts cumulative per-process energy counters into watts.
    ///
    /// The kernel counters are monotonic for a process lifetime, so a value
    /// that went backwards means the PID was reused and there is no valid
    /// delta. A process missing from `previous` has not been measured yet.
    static func watts(
        previous: [Int32: UInt64],
        current: [Int32: UInt64],
        elapsed: TimeInterval
    ) -> [Int32: Double] {
        guard elapsed > 0, !previous.isEmpty, !current.isEmpty else { return [:] }
        var result: [Int32: Double] = [:]
        result.reserveCapacity(min(previous.count, current.count))
        for (pid, energy) in current {
            guard let before = previous[pid], energy >= before else { continue }
            let joules = Double(energy - before) / 1_000_000_000.0
            result[pid] = joules / elapsed
        }
        return result
    }

    /// Keeps the heaviest applications, dropping readings too small to matter.
    static func rankedReadings(
        _ apps: [PowerStatusAppEnergyReading],
        limit: Int = 5,
        minimumWatts: Double = minimumReportedWatts
    ) -> [PowerStatusAppEnergyReading] {
        guard limit > 0, !apps.isEmpty else { return [] }
        if limit <= 32 {
            var top: [PowerStatusAppEnergyReading] = []
            top.reserveCapacity(min(limit, apps.count))
            for app in apps {
                insertIntoTop(app, top: &top, limit: limit, minimumWatts: minimumWatts)
            }
            return top
        }

        var filtered: [PowerStatusAppEnergyReading] = []
        filtered.reserveCapacity(apps.count)
        for app in apps where app.watts >= minimumWatts {
            filtered.append(app)
        }
        filtered.sort(by: isHigherRank)
        if filtered.count > limit {
            filtered.removeLast(filtered.count - limit)
        }
        return filtered
    }

    private static func isHigherRank(
        _ lhs: PowerStatusAppEnergyReading,
        _ rhs: PowerStatusAppEnergyReading
    ) -> Bool {
        if lhs.watts == rhs.watts { return lhs.name < rhs.name }
        return lhs.watts > rhs.watts
    }

    fileprivate static func insertIntoTop(
        _ candidate: PowerStatusAppEnergyReading,
        top: inout [PowerStatusAppEnergyReading],
        limit: Int,
        minimumWatts: Double
    ) {
        guard candidate.watts >= minimumWatts else { return }
        var insertIndex = top.count
        if insertIndex == limit {
            guard isHigherRank(candidate, top[insertIndex - 1]) else { return }
            insertIndex -= 1
        } else {
            top.append(candidate)
        }

        while insertIndex > 0, isHigherRank(candidate, top[insertIndex - 1]) {
            top[insertIndex] = top[insertIndex - 1]
            insertIndex -= 1
        }
        top[insertIndex] = candidate
    }
}

struct PowerStatusAppEnergyAggregator {
    private struct AppAccumulator {
        var name: String
        var watts: Double

        mutating func add(_ delta: Double, name: String) {
            watts += delta
            self.name = name
        }
    }

    private struct CachedOwner {
        let regularApp: PowerStatusAppIdentity?
        let closestApp: PowerStatusAppIdentity?
        let stepsToEnd: Int
    }

    static let smoothingAlpha = 0.35
    private static let maxParentDepth = 12
    private static let topAppLimit = 5

    private var appsByPID: [Int32: PowerStatusAppIdentity] = [:]
    private var parentPIDCache: [Int32: Int32] = [:]
    private var ownerCache: [Int32: CachedOwner] = [:]
    private var visitedPath: [Int32] = []
    private var appAccumulators: [String: AppAccumulator] = [:]
    private var smoothedWatts: [String: Double] = [:]
    private var nextSmoothedWatts: [String: Double] = [:]

    mutating func resetSmoothing() {
        smoothedWatts.removeAll(keepingCapacity: true)
    }

    mutating func aggregate(
        identities: [PowerStatusAppIdentity],
        previousEnergyByPID: [Int32: UInt64],
        currentEnergyByPID: [Int32: UInt64],
        elapsed: TimeInterval,
        minimumWatts: Double = PowerStatusAppEnergyMath.minimumReportedWatts,
        parentPID: (Int32) -> Int32?
    ) -> PowerStatusAppEnergySample {
        guard elapsed > 0, !previousEnergyByPID.isEmpty, !currentEnergyByPID.isEmpty else {
            return PowerStatusAppEnergySample(readings: [], hasMeasurements: true)
        }

        appsByPID.removeAll(keepingCapacity: true)
        appsByPID.reserveCapacity(identities.count)
        for app in identities where app.pid > 0 {
            appsByPID[app.pid] = app
        }
        guard !appsByPID.isEmpty else {
            return PowerStatusAppEnergySample(readings: [], hasMeasurements: true)
        }

        parentPIDCache.removeAll(keepingCapacity: true)
        ownerCache.removeAll(keepingCapacity: true)
        appAccumulators.removeAll(keepingCapacity: true)

        for (pid, energy) in currentEnergyByPID {
            guard let before = previousEnergyByPID[pid], energy >= before else { continue }
            guard let owner = resolveOwningApp(for: pid, parentPID: parentPID),
                  !owner.bundleID.isEmpty else { continue }
            let watts = (Double(energy - before) / 1_000_000_000.0) / elapsed
            appAccumulators[owner.bundleID, default: AppAccumulator(name: owner.name, watts: 0)]
                .add(watts, name: owner.name)
        }

        guard !appAccumulators.isEmpty else {
            return PowerStatusAppEnergySample(readings: [], hasMeasurements: true)
        }

        nextSmoothedWatts.removeAll(keepingCapacity: true)
        nextSmoothedWatts.reserveCapacity(appAccumulators.count)

        var top: [PowerStatusAppEnergyReading] = []
        top.reserveCapacity(min(Self.topAppLimit, appAccumulators.count))
        for (id, acc) in appAccumulators {
            let previous = smoothedWatts[id] ?? acc.watts
            let value = previous + Self.smoothingAlpha * (acc.watts - previous)
            nextSmoothedWatts[id] = value
            PowerStatusAppEnergyMath.insertIntoTop(
                PowerStatusAppEnergyReading(id: id, name: acc.name, watts: value),
                top: &top,
                limit: Self.topAppLimit,
                minimumWatts: minimumWatts
            )
        }

        swap(&smoothedWatts, &nextSmoothedWatts)
        return PowerStatusAppEnergySample(readings: top, hasMeasurements: true)
    }

    private mutating func resolveOwningApp(
        for pid: Int32,
        parentPID: (Int32) -> Int32?
    ) -> PowerStatusAppIdentity? {
        guard pid > 0 else { return nil }
        if let cached = ownerCache[pid] {
            return cached.regularApp ?? cached.closestApp
        }

        visitedPath.removeAll(keepingCapacity: true)
        visitedPath.reserveCapacity(Self.maxParentDepth)

        var current = pid
        var closestApp: PowerStatusAppIdentity?
        var regularApp: PowerStatusAppIdentity?
        var terminatedNaturally = false
        var tailCached: CachedOwner?

        for step in 0..<Self.maxParentDepth {
            let remaining = Self.maxParentDepth - step
            if let cached = ownerCache[current], cached.stepsToEnd <= remaining {
                if closestApp == nil { closestApp = cached.closestApp }
                if let cachedRegular = cached.regularApp { regularApp = cachedRegular }
                tailCached = cached
                terminatedNaturally = true
                break
            }

            if visitedPath.contains(current) { break }
            visitedPath.append(current)

            if let app = appsByPID[current] {
                if closestApp == nil { closestApp = app }
                if app.isRegular { regularApp = app }
            }

            let parent: Int32
            if let cachedParent = parentPIDCache[current] {
                parent = cachedParent
            } else {
                let resolved = parentPID(current) ?? 0
                parentPIDCache[current] = resolved
                parent = resolved
            }

            if parent <= 0 || parent == current {
                terminatedNaturally = true
                break
            }
            current = parent
        }

        if terminatedNaturally, !visitedPath.isEmpty {
            var suffixRegular = tailCached?.regularApp
            var suffixClosest = tailCached?.closestApp
            var suffixSteps = tailCached?.stepsToEnd ?? 0

            for node in visitedPath.reversed() {
                suffixSteps += 1
                if let app = appsByPID[node] {
                    suffixClosest = app
                    if suffixRegular == nil, app.isRegular {
                        suffixRegular = app
                    }
                }
                ownerCache[node] = CachedOwner(
                    regularApp: suffixRegular,
                    closestApp: suffixClosest,
                    stepsToEnd: suffixSteps
                )
            }
        }

        return regularApp ?? closestApp
    }
}

/// Measures per-application energy use from the kernel's per-process energy
/// counters, which are the same source Activity Monitor's energy figures are
/// derived from. The actor scans processes and aggregates their energy off the
/// main actor. Callers pass a value snapshot of running apps, then attach icons
/// to the returned top five.
actor PowerStatusAppEnergyMonitor {
    /// A longer gap (sleep, panel closed, stalled timer) makes the delta an
    /// average over an unknown window, so it starts a fresh baseline instead.
    private static let maximumSampleInterval: TimeInterval = 30

    private var baselineTimestamp: Date?
    private var baselineEnergyByPID: [Int32: UInt64] = [:]
    private var currentEnergyByPID: [Int32: UInt64] = [:]
    private var pidBuffer: [Int32] = []
    private var aggregator = PowerStatusAppEnergyAggregator()
    private var sessionID: Int?

    private static let emptySample = PowerStatusAppEnergySample(
        readings: [],
        hasMeasurements: false
    )

    /// Samples cumulative energy and returns the five heaviest applications
    /// since the previous call. The first call in a session only records a
    /// baseline. A newer session drops the previous counters so reopening the
    /// panel cannot compare across an idle gap.
    func sample(
        identities: [PowerStatusAppIdentity],
        now: Date = Date(),
        sessionID: Int
    ) -> PowerStatusAppEnergySample {
        guard !Task.isCancelled else { return Self.emptySample }
        if let currentSession = self.sessionID, sessionID < currentSession {
            return Self.emptySample
        }
        if self.sessionID != sessionID {
            self.sessionID = sessionID
            baselineTimestamp = nil
            baselineEnergyByPID.removeAll(keepingCapacity: true)
            aggregator.resetSmoothing()
        }

        readCumulativeEnergy(into: &currentEnergyByPID)
        defer {
            swap(&baselineEnergyByPID, &currentEnergyByPID)
            baselineTimestamp = now
        }

        guard let baselineTimestamp else { return Self.emptySample }
        let elapsed = now.timeIntervalSince(baselineTimestamp)
        guard elapsed > 0.2, elapsed <= Self.maximumSampleInterval else {
            aggregator.resetSmoothing()
            return Self.emptySample
        }

        return aggregator.aggregate(
            identities: identities,
            previousEnergyByPID: baselineEnergyByPID,
            currentEnergyByPID: currentEnergyByPID,
            elapsed: elapsed,
            parentPID: Self.parentPID(of:)
        )
    }

    // MARK: - Process inspection

    private static func parentPID(of pid: Int32) -> Int32? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        let result = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size)
        guard result == size else { return nil }
        return Int32(bitPattern: info.pbi_ppid)
    }

    /// Reads the lifetime energy counter (nanojoules) for every process this
    /// user can inspect. Processes owned by other users fail and are skipped.
    private func readCumulativeEnergy(into result: inout [Int32: UInt64]) {
        result.removeAll(keepingCapacity: true)
        let count = proc_listallpids(nil, 0)
        guard count > 0 else { return }

        let needed = Int(count) + 64
        if pidBuffer.count < needed {
            pidBuffer = [Int32](repeating: 0, count: needed)
        }
        let bytes = Int32(pidBuffer.count * MemoryLayout<Int32>.size)
        let filled = proc_listallpids(&pidBuffer, bytes)
        guard filled > 0 else { return }

        let filledCount = Int(filled)
        result.reserveCapacity(filledCount)
        for index in 0..<filledCount {
            let pid = pidBuffer[index]
            guard pid > 0 else { continue }

            var info = rusage_info_v6()
            let status = withUnsafeMutablePointer(to: &info) { pointer in
                pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { rebound in
                    proc_pid_rusage(pid, RUSAGE_INFO_V6, rebound)
                }
            }
            guard status == 0 else { continue }
            result[pid] = info.ri_energy_nj
        }
    }
}
