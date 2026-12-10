//
//  RootView.swift
//  flow
//
//  Root tab container. Selection persists across launches (@AppStorage).
//

import SwiftUI
import SwiftData
import SessionEngine
import AthleteFeatures
import DiagnosticsKit

struct RootView: View {
    @EnvironmentObject private var health: HealthKitService
    @Environment(\.modelContext) private var modelContext
    @Environment(\.scenePhase) private var scenePhase
    @Query private var snapshots: [MetricSnapshot]

    @AppStorage("flowSelectedTab") private var selectedTab = 0
    @AppStorage("hrMaxOverride") private var hrMaxOverride = 0
    @AppStorage("maxHRFormula") private var maxHRFormula: MaxHRFormula = .tanaka

    @StateObject private var viewModel: DashboardViewModel
    private let spar: SoloSparringModel

    init(health: HealthKitService, spar: SoloSparringModel) {
        _viewModel = StateObject(wrappedValue: DashboardViewModel(health: health))
        self.spar = spar
    }

    private static let sparTab = 3
    private static let settingsTab = 2

    @State private var showKcalPrompt = false
    @State private var kcalPlan: KcalHistoryUpdater.Plan?

    private var hrMax: Int {
        MaxHeartRate.effective(override: hrMaxOverride, age: health.ageInYears(), formula: maxHRFormula)
    }

    var body: some View {
        TabView(selection: $selectedTab) {
            SparView(hrMax: hrMax, model: spar)
                .tabItem { Label("Spar", systemImage: "figure.martial.arts") }
                .tag(Self.sparTab)

            OverviewView(viewModel: viewModel, refresh: refresh, openSpar: openSpar)
                .tabItem { Label("Overview", systemImage: "heart.text.square") }
                .tag(0)

            IntensityView(viewModel: viewModel, refresh: refresh, openSpar: openSpar)
                .tabItem { Label("Intensity", systemImage: "flame") }
                .tag(1)

            SettingsView(health: health, resolvedAge: health.ageInYears(), onChange: refresh)
                .tabItem { Label("Settings", systemImage: "gearshape") }
                .tag(2)
        }
        .task {
            viewModel.primeFromCache(snapshots.first)
            viewModel.primeIntensities()
            do {
                try await health.requestAuthorization()
            } catch {
                ErrorLog.shared.error("Health", "Health authorization request failed", error: error)
            }
            await refresh()
            offerCalorieUpdate()
        }
        .alert(kcalPromptTitle, isPresented: $showKcalPrompt) {
            Button("Update") {
                UserDefaults.standard.set(true, forKey: KcalHistoryUpdater.promptedKey)
                selectedTab = Self.settingsTab
                Task {
                    await KcalHistoryUpdater.shared.run(context: modelContext)
                    await refresh()
                }
            }
            Button("Not Now", role: .cancel) {
                UserDefaults.standard.set(true, forKey: KcalHistoryUpdater.promptedKey)
            }
        } message: {
            Text("BJJ, wrestling and kickboxing now count 75% of the heart-rate estimate. Your old numbers are backed up first. You can also do this later in Settings.")
        }
        // Training sessions not yet in Health are retried at launch and on
        // every return to the foreground, whichever tab is showing.
        .onChange(of: scenePhase, initial: true) { _, phase in
            guard phase == .active else { return }
            Task { await HealthSessionSync.shared.syncPending(context: modelContext) }
        }
    }

    /// Asked once: past sessions on the old calorie estimate can be updated.
    private func offerCalorieUpdate() {
        guard !UserDefaults.standard.bool(forKey: KcalHistoryUpdater.promptedKey) else { return }
        let plan = KcalHistoryUpdater.plan(context: modelContext)
        guard plan.sessions > 0 else { return }
        kcalPlan = plan
        showKcalPrompt = true
    }

    private var kcalPromptTitle: String {
        guard let plan = kcalPlan else { return "Update past sessions?" }
        let sessions = plan.sessions == 1 ? "1 past session" : "\(plan.sessions) past sessions"
        return "Update \(sessions) to the new calorie estimate? \(Int(plan.oldKcal.rounded()).formatted()) → \(Int(plan.newKcal.rounded()).formatted()) kcal"
    }

    private func openSpar() {
        selectedTab = Self.sparTab
    }

    private func refresh() async {
        await viewModel.refresh(hrMaxOverride: hrMaxOverride, formula: maxHRFormula, context: modelContext)
    }
}
