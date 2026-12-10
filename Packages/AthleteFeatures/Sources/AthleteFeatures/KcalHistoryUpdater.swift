//
//  KcalHistoryUpdater.swift
//  AthleteFeatures
//
//  Brings past sessions up to the current calorie model (CalorieModel):
//  their stored active calories and the energy in their Health workout.
//  Runs only when the athlete taps Update. Before anything is written, every
//  session's old numbers go to Documents/flow-kcal-v1-backup.csv. A session
//  whose Health write fails keeps its old numbers and is listed to retry;
//  running it again skips sessions already updated.
//

#if os(iOS)
import Foundation
import Observation
import SwiftData
import Persistence
import SessionEngine

@MainActor
@Observable
public final class KcalHistoryUpdater {
    public static let shared = KcalHistoryUpdater()

    /// What an update would change.
    public struct Plan: Equatable {
        public let sessions: Int
        public let oldKcal: Double
        public let newKcal: Double
    }

    public enum State: Equatable {
        case idle
        case running(done: Int, total: Int)
        /// `failed`: sessions left on the old numbers, with why.
        case finished(updated: Int, failed: [String])
    }

    public private(set) var state: State = .idle

    /// Set once the one-time launch prompt has been answered.
    public static let promptedKey = "kcalModelV2Prompted"
    private static let leftoversKey = "kcalModelLeftoverSamples"
    public static let backupFileName = "flow-kcal-v1-backup.csv"

    private let health = HealthWorkoutWriter()

    private init() {}

    public var isRunning: Bool {
        if case .running = state { return true }
        return false
    }

    /// Sessions in Health still on an older model. Sessions not in Health
    /// yet are left to the save queue, which computes them with the current one.
    public static func pending(context: ModelContext) -> [TrainingSessionRecord] {
        let current = CalorieModel.version
        let descriptor = FetchDescriptor<TrainingSessionRecord>(
            predicate: #Predicate { $0.kcalModelVersion < current && $0.endedAt != nil && $0.healthKitWorkoutID != nil },
            sortBy: [SortDescriptor(\.startedAt)]
        )
        return ((try? context.fetch(descriptor)) ?? []).filter { WorkoutKind(rawValue: $0.kindRaw) != nil }
    }

    public static func plan(context: ModelContext) -> Plan {
        let records = pending(context: context)
        let old = records.reduce(0) { $0 + ($1.activeCalories ?? 0) }
        let new = records.reduce(0) { total, record in
            guard let kcal = record.activeCalories, let kind = WorkoutKind(rawValue: record.kindRaw) else { return total }
            return total + CalorieModel.updated(fromVersion1: kcal, kind: kind)
        }
        return Plan(sessions: records.count, oldKcal: old, newKcal: new)
    }

    /// Updates every pending session, one at a time.
    public func run(context: ModelContext) async {
        guard !isRunning else { return }
        let records = Self.pending(context: context)
            .filter { !HealthSessionSync.shared.isBusy($0) }
        state = .running(done: 0, total: records.count)
        await health.requestAuthorization()
        await retryLeftovers()

        do {
            try Self.backUp(records)
        } catch {
            // No backup, no changes.
            state = .finished(updated: 0, failed: ["Couldn't save the backup file: \(error.localizedDescription)"])
            return
        }

        var updated = 0
        var failed: [String] = []
        for (index, record) in records.enumerated() {
            if let kind = WorkoutKind(rawValue: record.kindRaw), !record.isDeleted {
                do {
                    try await update(record, kind: kind, context: context)
                    updated += 1
                } catch {
                    let day = record.startedAt.formatted(date: .abbreviated, time: .omitted)
                    failed.append("\(kind.label), \(day): \(error.localizedDescription)")
                }
            }
            state = .running(done: index + 1, total: records.count)
        }
        state = .finished(updated: updated, failed: failed)
    }

    public func reset() {
        if !isRunning { state = .idle }
    }

    private func update(_ record: TrainingSessionRecord, kind: WorkoutKind, context: ModelContext) async throws {
        let factor = CalorieModel.sportFactor(for: kind)
        let result = try await health.updateEnergy(sessionID: record.id, kind: kind, factor: factor)
        if !result.leftovers.isEmpty { addLeftovers(result.leftovers) }
        // Health was already current (an earlier run stopped before this
        // point): the stored number is still on the old model either way.
        if let kcal = record.activeCalories {
            record.activeCalories = CalorieModel.updated(fromVersion1: kcal, kind: kind)
        }
        record.kcalModelVersion = CalorieModel.version
        record.healthKitWorkoutID = result.workoutID
        try context.save()
    }

    // MARK: - Backup

    /// Appends each session's current numbers; never overwrites earlier rows.
    static func backUp(_ records: [TrainingSessionRecord]) throws {
        guard !records.isEmpty else { return }
        let url = try FileManager.default.url(for: .documentDirectory, in: .userDomainMask,
                                              appropriateFor: nil, create: true)
            .appendingPathComponent(backupFileName)
        let stamp = Date().formatted(.iso8601)
        var text = FileManager.default.fileExists(atPath: url.path)
            ? "" : "session_id,started_at,kind,kcal_model_version,active_kcal,health_workout_id,backed_up_at\n"
        for record in records {
            let kcal = record.activeCalories.map { String(format: "%.3f", $0) } ?? ""
            text += [record.id.uuidString, record.startedAt.formatted(.iso8601), record.kindRaw,
                     String(record.kcalModelVersion), kcal, record.healthKitWorkoutID?.uuidString ?? "", stamp]
                .joined(separator: ",") + "\n"
        }
        let data = Data(text.utf8)
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: data)
        } else {
            try data.write(to: url, options: .atomic)
        }
    }

    // MARK: - Leftover samples

    /// Superseded samples Health didn't delete last time: they'd count
    /// twice in daily totals, so they're retried before every run.
    private func retryLeftovers() async {
        let stored = UserDefaults.standard.dictionary(forKey: Self.leftoversKey) as? [String: [String]] ?? [:]
        guard !stored.isEmpty else { return }
        let ids = stored.mapValues { $0.compactMap(UUID.init(uuidString:)) }
        let remaining = await health.deleteSamples(ids)
        saveLeftovers(remaining)
    }

    private func addLeftovers(_ more: [String: [UUID]]) {
        let stored = UserDefaults.standard.dictionary(forKey: Self.leftoversKey) as? [String: [String]] ?? [:]
        var ids = stored.mapValues { $0.compactMap(UUID.init(uuidString:)) }
        ids.merge(more) { $0 + $1 }
        saveLeftovers(ids)
    }

    private func saveLeftovers(_ ids: [String: [UUID]]) {
        let strings = ids.filter { !$0.value.isEmpty }.mapValues { $0.map(\.uuidString) }
        UserDefaults.standard.set(strings.isEmpty ? nil : strings, forKey: Self.leftoversKey)
    }
}
#endif
