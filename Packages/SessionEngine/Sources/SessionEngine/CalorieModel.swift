//
//  CalorieModel.swift
//  SessionEngine
//
//  Which calorie estimate a session carries. Keytel reads heart rate as if
//  it were steady aerobic work. In grappling and striking, grip fights,
//  isometric holds, breath-holding and adrenaline push heart rate up without
//  the oxygen use to match, so the plain formula reads high. An 8-week energy
//  balance (logged intake vs weight trend, 2026-10/12) put it about 30% high,
//  so version 2 keeps 75% of it.
//
//  Version 1 is the plain formula; sessions saved before this carry no tag.
//  Every workout and energy sample flow writes is tagged with the version,
//  so other apps (bioAlchemist) know not to discount it again.
//

import Foundation

public enum CalorieModel {
    /// The model new sessions use.
    public static let version = 2
    public static let name = "keytel2005"

    /// Health metadata keys on flow's workouts and energy samples.
    public enum MetadataKey {
        public static let model = "sw.kcalModel"
        public static let sportFactor = "sw.kcalSportFactor"
        public static let version = "sw.kcalModelVersion"
    }

    /// Share of Keytel active energy kept for a sport.
    public static func sportFactor(for kind: WorkoutKind) -> Double {
        switch kind {
        case .jiujitsu, .wrestling, .kickboxing: return 0.75
        }
    }

    /// Tags for a workout or energy sample saved with the current model.
    public static func metadata(for kind: WorkoutKind) -> [String: Any] {
        [
            MetadataKey.model: name,
            MetadataKey.sportFactor: sportFactor(for: kind),
            MetadataKey.version: version,
        ]
    }

    /// The model version a workout was saved with: 1 when untagged.
    public static func version(of metadata: [String: Any]?) -> Int {
        guard let value = metadata?[MetadataKey.version] else { return 1 }
        if let number = value as? NSNumber { return number.intValue }
        if let int = value as? Int { return int }
        return 1
    }

    /// Version 1 energy as the current model gives it. The factor applies
    /// after the 1-MET floor, so scaling the total is exact.
    public static func updated(fromVersion1 kcal: Double, kind: WorkoutKind) -> Double {
        kcal * sportFactor(for: kind)
    }
}
