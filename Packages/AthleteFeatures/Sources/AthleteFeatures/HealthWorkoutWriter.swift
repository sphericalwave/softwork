//
//  HealthWorkoutWriter.swift
//  AthleteFeatures
//
//  HealthKit is the long-term home of a training session: the workout,
//  every heart-rate reading, and the estimated active energy. Also reads the
//  calorie profile (sex, weight, age), with Settings values taking priority.
//

#if os(iOS)
import Foundation
import HealthKit
import SessionEngine

/// UserDefaults keys shared with the app's Settings screen.
public enum CalorieSettingsKeys {
    /// Body weight in kg; 0 means "use Health".
    public static let weightKg = "calorieWeightKg"
    /// `CalorieProfile.Sex.rawValue`; empty means "use Health".
    public static let sex = "calorieSex"
}

/// Everything training sessions write to and read from Health. The app asks
/// for these together with its dashboard types in one request, so the user
/// sees a single Health sheet instead of a second one at Start Training.
public enum TrainingHealthTypes {
    public static var share: Set<HKSampleType> {
        [HKObjectType.workoutType(), HKQuantityType(.heartRate), HKQuantityType(.activeEnergyBurned)]
    }

    public static var read: Set<HKObjectType> {
        [
            HKObjectType.workoutType(),
            HKQuantityType(.bodyMass),
            HKCharacteristicType(.biologicalSex),
            HKCharacteristicType(.dateOfBirth),
        ]
    }
}

@MainActor
final class HealthWorkoutWriter {
    private let store = HKHealthStore()
    private let heartRate = HKQuantityType(.heartRate)
    private let activeEnergy = HKQuantityType(.activeEnergyBurned)
    private let bpmUnit = HKUnit.count().unitDivided(by: .minute())

    enum WriteError: LocalizedError {
        case unavailable
        case noWorkout
        case workoutsNotAllowed

        var errorDescription: String? {
            switch self {
            case .unavailable: return "Health isn't available on this device."
            case .noWorkout: return "Health didn't return the saved workout."
            case .workoutsNotAllowed: return "flow isn't allowed to save workouts to Health."
            }
        }
    }

    /// A no-op once the app's launch request (which includes these types) is answered.
    func requestAuthorization() async {
        guard HKHealthStore.isHealthDataAvailable() else { return }
        do {
            try await store.requestAuthorization(toShare: TrainingHealthTypes.share, read: TrainingHealthTypes.read)
        } catch {
            print("HealthWorkoutWriter: authorization request failed: \(error)")
        }
    }

    /// Settings values first, then Health; nil if sex, weight or age is unknown.
    func calorieProfile() async -> CalorieProfile? {
        let defaults = UserDefaults.standard
        let sex = CalorieProfile.Sex(rawValue: defaults.string(forKey: CalorieSettingsKeys.sex) ?? "")
            ?? healthSex()
        let storedWeight = defaults.double(forKey: CalorieSettingsKeys.weightKg)
        let weight = storedWeight > 0 ? storedWeight : await latestWeightKg()
        guard let sex, let weight, let age = healthAge() else { return nil }
        return CalorieProfile(sex: sex, weightKg: weight, age: age)
    }

    /// The workout flow already saved for this session, found by its sync
    /// identifier — covers an app kill between the save and recording it.
    func savedWorkoutID(sessionID: UUID) async -> UUID? {
        let predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [
            HKQuery.predicateForObjects(withMetadataKey: HKMetadataKeySyncIdentifier,
                                        allowedValues: [sessionID.uuidString]),
            HKQuery.predicateForObjects(from: HKSource.default()),
        ])
        let descriptor = HKSampleQueryDescriptor(predicates: [.workout(predicate)], sortDescriptors: [], limit: 1)
        return try? await descriptor.result(for: store).first?.uuid
    }

    /// True if heart rate copied from another workout lies between `start` and `end`.
    func hasCopiedHeartRate(from start: Date, to end: Date) async -> Bool {
        let predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [
            HKQuery.predicateForSamples(withStart: start, end: end, options: .strictStartDate),
            HKQuery.predicateForObjects(withMetadataKey: HeartRateCopy.batchMetadataKey),
        ])
        let descriptor = HKSampleQueryDescriptor(
            predicates: [.quantitySample(type: heartRate, predicate: predicate)],
            sortDescriptors: [], limit: 1
        )
        return !((try? await descriptor.result(for: store)) ?? []).isEmpty
    }

    /// Heart rate flow itself saved between `start` and `end`: a past
    /// session's readings, once its buffer file is gone.
    func heartRatePoints(from start: Date, to end: Date) async -> [HRPoint] {
        let predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [
            HKQuery.predicateForSamples(withStart: start, end: end, options: .strictStartDate),
            HKQuery.predicateForObjects(from: HKSource.default()),
        ])
        let descriptor = HKSampleQueryDescriptor(
            predicates: [.quantitySample(type: heartRate, predicate: predicate)],
            sortDescriptors: [SortDescriptor(\.startDate)]
        )
        let samples = (try? await descriptor.result(for: store)) ?? []
        return samples.map {
            HRPoint(t: $0.startDate.timeIntervalSince(start),
                    bpm: Int($0.quantity.doubleValue(for: bpmUnit).rounded()))
        }
    }

    /// Saves the session as a `kind` workout. The session id is the sync
    /// identifier, so a retry after a crash replaces rather than duplicates
    /// the workout. Heart rate or energy the user hasn't allowed is left out,
    /// rather than failing the whole workout on every retry.
    func save(_ summary: TrainingSummary, kind: WorkoutKind, sessionID: UUID) async throws -> UUID {
        guard HKHealthStore.isHealthDataAvailable() else { throw WriteError.unavailable }
        guard store.authorizationStatus(for: .workoutType()) != .sharingDenied else {
            throw WriteError.workoutsNotAllowed
        }
        let config = HKWorkoutConfiguration()
        config.activityType = kind.activityType
        config.locationType = .indoor
        let builder = HKWorkoutBuilder(healthStore: store, configuration: config, device: .local())

        let start = summary.startedAt
        let end = start.addingTimeInterval(summary.duration)
        func date(_ t: TimeInterval) -> Date { start.addingTimeInterval(t) }

        _ = try await builder.beginCollection(at: start)
        var samples: [HKSample] = summary.points.map { point in
            HKQuantitySample(type: heartRate,
                             quantity: HKQuantity(unit: bpmUnit, doubleValue: Double(point.bpm)),
                             start: date(point.t), end: date(point.t))
        }
        // Tagged with the calorie model, so other apps don't discount it again.
        let model = CalorieModel.metadata(for: summary.kind)
        samples += summary.energy.map { interval in
            HKQuantitySample(type: activeEnergy,
                             quantity: HKQuantity(unit: .kilocalorie(), doubleValue: interval.kcal),
                             start: date(interval.start), end: date(interval.end), metadata: model)
        }
        samples.removeAll { store.authorizationStatus(for: $0.sampleType) != .sharingAuthorized }
        if !samples.isEmpty {
            _ = try await builder.addSamples(samples)
        }
        let segments = summary.rounds.map { round in
            HKWorkoutEvent(type: .segment,
                           dateInterval: DateInterval(start: date(round.start), end: date(round.end)),
                           metadata: nil)
        }
        if !segments.isEmpty {
            _ = try await builder.addWorkoutEvents(segments)
        }
        var metadata: [String: Any] = [
            HKMetadataKeyIndoorWorkout: true,
            // Health has no jiu-jitsu type: Jiu-Jitsu is saved as Martial
            // Arts and named here, for apps that read the brand name.
            HKMetadataKeyWorkoutBrandName: kind.label,
            HKMetadataKeySyncIdentifier: sessionID.uuidString,
            HKMetadataKeySyncVersion: 1,
        ]
        if !summary.energy.isEmpty { metadata.merge(model) { _, new in new } }
        _ = try await builder.addMetadata(metadata)
        _ = try await builder.endCollection(at: end)
        guard let workout = try await builder.finishWorkout() else { throw WriteError.noWorkout }
        return workout.uuid
    }

    /// Removes the session's workout and the heart rate and energy flow saved
    /// for it, so it can be saved again. Health workouts can't be edited.
    func deleteSession(sessionID: UUID, from start: Date, to end: Date) async throws {
        let ours = HKQuery.predicateForObjects(from: HKSource.default())
        let workout = NSCompoundPredicate(andPredicateWithSubpredicates: [
            HKQuery.predicateForObjects(withMetadataKey: HKMetadataKeySyncIdentifier,
                                        allowedValues: [sessionID.uuidString]),
            ours,
        ])
        _ = try await store.deleteObjects(of: .workoutType(), predicate: workout)
        let window = NSCompoundPredicate(andPredicateWithSubpredicates: [
            HKQuery.predicateForSamples(withStart: start, end: end, options: .strictStartDate),
            ours,
        ])
        for type in [heartRate, activeEnergy] where store.authorizationStatus(for: type) == .sharingAuthorized {
            _ = try await store.deleteObjects(of: type, predicate: window)
        }
    }

    // MARK: - Calorie model update

    /// What `updateEnergy` did.
    struct EnergyUpdate {
        /// The session's workout after the update.
        let workoutID: UUID
        /// True when the workout already carried the current model.
        let wasCurrent: Bool
        /// Superseded samples Health didn't delete; retry with `deleteSamples`.
        let leftovers: [String: [UUID]]
    }

    /// Re-saves a session's workout with its active energy × `factor`,
    /// tagged with the current calorie model. Health workouts can't be
    /// edited, so the workout is rebuilt from what flow saved: the same
    /// type, times, events, metadata and heart rate (each reading keeps its
    /// own metadata, so copies stay marked), plus the scaled energy. The new
    /// workout carries a higher sync version and replaces the old one; the
    /// old readings and energy are deleted only after it is saved, so a
    /// failure midway leaves the session as it was. Other apps' samples are
    /// never touched.
    func updateEnergy(sessionID: UUID, kind: WorkoutKind, factor: Double) async throws -> EnergyUpdate {
        guard HKHealthStore.isHealthDataAvailable() else { throw WriteError.unavailable }
        let ours = HKQuery.predicateForObjects(from: HKSource.default())
        let byID = NSCompoundPredicate(andPredicateWithSubpredicates: [
            HKQuery.predicateForObjects(withMetadataKey: HKMetadataKeySyncIdentifier,
                                        allowedValues: [sessionID.uuidString]),
            ours,
        ])
        let found = HKSampleQueryDescriptor(predicates: [.workout(byID)], sortDescriptors: [], limit: 1)
        guard let old = try await found.result(for: store).first else { throw WriteError.noWorkout }
        if CalorieModel.version(of: old.metadata) >= CalorieModel.version {
            return EnergyUpdate(workoutID: old.uuid, wasCurrent: true, leftovers: [:])
        }
        guard store.authorizationStatus(for: .workoutType()) == .sharingAuthorized,
              store.authorizationStatus(for: activeEnergy) == .sharingAuthorized else {
            throw WriteError.workoutsNotAllowed
        }

        let window = NSCompoundPredicate(andPredicateWithSubpredicates: [
            HKQuery.predicateForSamples(withStart: old.startDate, end: old.endDate, options: .strictStartDate),
            ours,
        ])
        // Heart rate flow may no longer be allowed to write: then it stays
        // where it is, unassociated, rather than being deleted.
        let moveHeartRate = store.authorizationStatus(for: heartRate) == .sharingAuthorized
        let oldHeartRate = moveHeartRate ? try await samples(heartRate, matching: window) : []
        let oldEnergy = try await samples(activeEnergy, matching: window)

        let model = CalorieModel.metadata(for: kind)
        var copies: [HKSample] = oldHeartRate.map {
            HKQuantitySample(type: heartRate, quantity: $0.quantity, start: $0.startDate, end: $0.endDate,
                             metadata: $0.metadata)
        }
        copies += oldEnergy.map {
            let kcal = $0.quantity.doubleValue(for: .kilocalorie()) * factor
            return HKQuantitySample(type: activeEnergy, quantity: HKQuantity(unit: .kilocalorie(), doubleValue: kcal),
                                    start: $0.startDate, end: $0.endDate,
                                    metadata: ($0.metadata ?? [:]).merging(model) { _, new in new })
        }

        let config = HKWorkoutConfiguration()
        config.activityType = old.workoutActivityType
        if let indoor = old.metadata?[HKMetadataKeyIndoorWorkout] as? Bool {
            config.locationType = indoor ? .indoor : .outdoor
        }
        var metadata = (old.metadata ?? [:]).merging(model) { _, new in new }
        let oldVersion = (old.metadata?[HKMetadataKeySyncVersion] as? NSNumber)?.intValue ?? 1
        metadata[HKMetadataKeySyncVersion] = oldVersion + 1

        let builder = HKWorkoutBuilder(healthStore: store, configuration: config, device: .local())
        let workout: HKWorkout
        do {
            _ = try await builder.beginCollection(at: old.startDate)
            if !copies.isEmpty {
                _ = try await builder.addSamples(copies)
            }
            if let events = old.workoutEvents, !events.isEmpty {
                _ = try await builder.addWorkoutEvents(events)
            }
            _ = try await builder.addMetadata(metadata)
            _ = try await builder.endCollection(at: old.endDate)
            guard let finished = try await builder.finishWorkout() else { throw WriteError.noWorkout }
            workout = finished
        } catch {
            // Samples the builder already saved go too, so Health stays as it was.
            builder.discardWorkout()
            let saved = Set(copies.map(\.uuid))
            for type in [heartRate, activeEnergy] {
                _ = try? await store.deleteObjects(of: type, predicate: HKQuery.predicateForObjects(with: saved))
            }
            throw error
        }

        // The new workout replaces the old one by sync version; delete the
        // old one outright too, in case Health kept it.
        _ = try? await store.deleteObjects(of: .workoutType(), predicate: HKQuery.predicateForObject(with: old.uuid))
        let superseded = [heartRate.identifier: oldHeartRate.map(\.uuid),
                          activeEnergy.identifier: oldEnergy.map(\.uuid)]
        let leftovers = await deleteSamples(superseded)
        return EnergyUpdate(workoutID: workout.uuid, wasCurrent: false, leftovers: leftovers)
    }

    /// Deletes flow's own samples by id, keyed by quantity type identifier.
    /// Returns what couldn't be deleted, in the same shape.
    func deleteSamples(_ ids: [String: [UUID]]) async -> [String: [UUID]] {
        var failed: [String: [UUID]] = [:]
        for (identifier, uuids) in ids where !uuids.isEmpty {
            let type = HKQuantityType(HKQuantityTypeIdentifier(rawValue: identifier))
            let predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [
                HKQuery.predicateForObjects(with: Set(uuids)),
                HKQuery.predicateForObjects(from: HKSource.default()),
            ])
            do {
                _ = try await store.deleteObjects(of: type, predicate: predicate)
            } catch {
                print("HealthWorkoutWriter: couldn't delete superseded \(identifier) samples: \(error)")
                failed[identifier] = uuids
            }
        }
        return failed
    }

    private func samples(_ type: HKQuantityType, matching predicate: NSPredicate) async throws -> [HKQuantitySample] {
        let query = HKSampleQueryDescriptor(predicates: [.quantitySample(type: type, predicate: predicate)],
                                            sortDescriptors: [SortDescriptor(\.startDate)])
        return try await query.result(for: store)
    }

    // MARK: - Profile reads

    private func healthSex() -> CalorieProfile.Sex? {
        switch (try? store.biologicalSex())?.biologicalSex {
        case .some(.male): return .male
        case .some(.female): return .female
        default: return nil
        }
    }

    private func healthAge() -> Int? {
        guard let components = try? store.dateOfBirthComponents(),
              let birthDate = Calendar.current.date(from: components) else { return nil }
        return Calendar.current.dateComponents([.year], from: birthDate, to: Date()).year
    }

    private func latestWeightKg() async -> Double? {
        let descriptor = HKSampleQueryDescriptor(
            predicates: [.quantitySample(type: HKQuantityType(.bodyMass))],
            sortDescriptors: [SortDescriptor(\.endDate, order: .reverse)],
            limit: 1
        )
        let sample = try? await descriptor.result(for: store).first
        return sample?.quantity.doubleValue(for: .gramUnit(with: .kilo))
    }
}

extension WorkoutKind {
    var activityType: HKWorkoutActivityType {
        switch self {
        case .jiujitsu: return .martialArts
        case .wrestling: return .wrestling
        case .kickboxing: return .kickboxing
        }
    }
}
#endif
