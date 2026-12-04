import SwiftUI

/// App Settings (⌘,): the set-once analysis options, so the Analyze menu holds only actions.
struct SettingsView: View {
    @EnvironmentObject private var runner: AnalyzerRunner
    @AppStorage(AnalysisSettings.engineKey) private var engine = AnalysisSettings.Engine.butter.rawValue
    @AppStorage(AnalysisSettings.onsetModeKey) private var onsetMode = AnalysisSettings.OnsetMode.standard.rawValue
    @AppStorage(AnalysisSettings.onsetDensityKey) private var onsetDensity = AnalysisSettings.OnsetDensity.med.rawValue
    @AppStorage(AnalysisSettings.reanalyzeReplacesEditedOnsetsKey) private var replacesEditedOnsets = true
    @AppStorage("parallelWorkers") private var parallelWorkers = 0
    @AppStorage("snapToZeroCrossings") private var snapToZeroCrossings = true

    var body: some View {
        Form {
            Section {
                Picker("Engine", selection: $engine) {
                    ForEach(AnalysisSettings.Engine.allCases) { Text($0.label).tag($0.rawValue) }
                }
                Picker("Onset scan", selection: $onsetMode) {
                    ForEach(AnalysisSettings.OnsetMode.allCases) { Text($0.label).tag($0.rawValue) }
                }
                .disabled(engine != AnalysisSettings.Engine.butter.rawValue)
                Picker("Onset density", selection: $onsetDensity) {
                    ForEach(AnalysisSettings.OnsetDensity.allCases) { Text($0.label).tag($0.rawValue) }
                }
                Toggle("Re-analyze replaces edited onsets", isOn: $replacesEditedOnsets)
            } header: {
                Text("Analysis")
            } footer: {
                Text("Used by every Analyze and Re-analyze action, including folder batches. Try settings on a file with Tune Onsets before analyzing a library.")
                    .foregroundStyle(.secondary)
            }

            Section {
                Picker("Files in parallel", selection: $parallelWorkers) {
                    ForEach(AnalysisSettings.parallelWorkerOptions(), id: \.self) { Text("\($0)").tag($0) }
                }
            } header: {
                Text("Performance")
            } footer: {
                Text("Up to \(AnalysisSettings.safeMaxParallelWorkers) on this Mac. Each analyzer worker uses roughly 600–800 MB.")
                    .foregroundStyle(.secondary)
            }

            Section {
                Toggle("Snap edits to zero crossings", isOn: $snapToZeroCrossings)
            } header: {
                Text("Editor")
            } footer: {
                Text("On commit, onset / selection / loop / seek times move to the nearest zero crossing (±6 ms). Hold Option to place exactly.")
                    .foregroundStyle(.secondary)
            }

            Section("Log") {
                Toggle("Verbose analyzer log", isOn: $runner.verboseLog)
            }
        }
        .formStyle(.grouped)
        .frame(width: 480)
        .fixedSize(horizontal: false, vertical: true)
        .onAppear {
            parallelWorkers = parallelWorkers <= 0
                ? AnalysisSettings.defaultParallelWorkers
                : AnalysisSettings.clamp(parallelWorkers)
        }
        .onChange(of: parallelWorkers) { _, value in
            runner.maxWorkers = AnalysisSettings.clamp(value)
        }
    }
}
