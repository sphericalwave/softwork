import XCTest
@testable import SessionEngine

final class CalorieModelTests: XCTestCase {

    private let male = CalorieProfile(sex: .male, weightKg: 90, age: 43)

    func testCombatSportsKeepThreeQuarters() {
        for kind in WorkoutKind.allCases {
            XCTAssertEqual(CalorieModel.sportFactor(for: kind), 0.75)
        }
    }

    func testEnergyScaledByFactor() {
        let points = (0..<600).map { HRPoint(t: TimeInterval($0), bpm: 120) }
        let raw = CalorieEstimator.activeEnergy(points: points, profile: male).reduce(0) { $0 + $1.kcal }
        let scaled = CalorieEstimator.activeEnergy(points: points, profile: male, factor: 0.75).reduce(0) { $0 + $1.kcal }
        XCTAssertGreaterThan(raw, 0)
        XCTAssertEqual(scaled, raw * 0.75, accuracy: 1e-9)
    }

    func testSummaryUsesSportFactor() throws {
        let points = (0..<600).map { HRPoint(t: TimeInterval($0), bpm: 120) }
        let raw = CalorieEstimator.activeEnergy(points: points, profile: male).reduce(0) { $0 + $1.kcal }
        let summary = TrainingSummary(startedAt: Date(), duration: 600, kind: .jiujitsu, hrMax: 191,
                                      points: points, rounds: [], profile: male)
        XCTAssertEqual(try XCTUnwrap(summary.activeCalories), raw * 0.75, accuracy: 1e-9)
    }

    /// Updating a version 1 total gives what version 2 computes from the same readings.
    func testUpdatingVersion1MatchesRecompute() throws {
        let points = (0..<900).map { HRPoint(t: TimeInterval($0), bpm: 90 + $0 % 60) }
        let v1 = CalorieEstimator.activeEnergy(points: points, profile: male).reduce(0) { $0 + $1.kcal }
        let v2 = TrainingSummary(startedAt: Date(), duration: 900, kind: .kickboxing, hrMax: 191,
                                 points: points, rounds: [], profile: male)
        XCTAssertEqual(CalorieModel.updated(fromVersion1: v1, kind: .kickboxing),
                       try XCTUnwrap(v2.activeCalories), accuracy: 1e-9)
    }

    func testVersionFromMetadata() {
        XCTAssertEqual(CalorieModel.version(of: nil), 1)
        XCTAssertEqual(CalorieModel.version(of: ["other": 1]), 1)
        XCTAssertEqual(CalorieModel.version(of: CalorieModel.metadata(for: .jiujitsu)), CalorieModel.version)
        XCTAssertEqual(CalorieModel.version(of: [CalorieModel.MetadataKey.version: NSNumber(value: 2)]), 2)
    }
}
