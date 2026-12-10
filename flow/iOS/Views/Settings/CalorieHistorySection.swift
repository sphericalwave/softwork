//
//  CalorieHistorySection.swift
//  flow
//
//  Settings row that brings past sessions up to the current calorie
//  estimate (KcalHistoryUpdater): what it would change, progress while it
//  runs, and what happened, with retry for any it couldn't update.
//

import SwiftUI
import SwiftData
import AthleteFeatures

struct CalorieHistorySection: View {
    /// Reloads the dashboard after sessions change.
    let onChange: () async -> Void

    @Environment(\.modelContext) private var modelContext
    @State private var plan: KcalHistoryUpdater.Plan?
    private var updater: KcalHistoryUpdater { .shared }

    var body: some View {
        Section {
            content
        } header: {
            Text("Past Sessions")
        } footer: {
            Text("Jiu-jitsu, wrestling and kickboxing now count 75% of the heart-rate estimate, which reads high for grappling and striking. Updating changes the sessions already in Health. Your old numbers are saved to a backup file on this phone first.")
        }
        .task(id: updater.state) { refreshPlan() }
    }

    @ViewBuilder private var content: some View {
        switch updater.state {
        case .running(let done, let total):
            HStack {
                ProgressView()
                Text("Updating \(done) of \(total)…")
                    .foregroundStyle(.secondary)
            }
            ProgressView(value: Double(done), total: Double(max(total, 1)))
        case .finished(let updated, let failed):
            Label(updated == 1 ? "Updated 1 session" : "Updated \(updated) sessions",
                  systemImage: "checkmark.circle.fill")
                .foregroundStyle(.green)
            if !failed.isEmpty {
                ForEach(failed, id: \.self) { message in
                    Text("Not updated · \(message)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                updateButton(title: "Retry")
            }
        case .idle:
            if let plan, plan.sessions > 0 {
                VStack(alignment: .leading, spacing: 4) {
                    Text("\(plan.sessions) sessions use the old estimate")
                    Text("\(Int(plan.oldKcal.rounded()).formatted()) → \(Int(plan.newKcal.rounded()).formatted()) kcal")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                updateButton(title: "Recalculate Past Sessions")
            } else {
                Label("All sessions use the current estimate", systemImage: "checkmark.circle")
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func updateButton(title: String) -> some View {
        Button {
            Task {
                await updater.run(context: modelContext)
                await onChange()
            }
        } label: {
            Text(title)
                .fontWeight(.semibold)
                .frame(maxWidth: .infinity, minHeight: 44)
        }
        .disabled(updater.isRunning)
    }

    private func refreshPlan() {
        plan = KcalHistoryUpdater.plan(context: modelContext)
    }
}
