import Foundation

/// Runs analysis through a pool of persistent Python workers. Each worker
/// imports librosa/essentia once (the expensive part, ~1 min) and then
/// analyzes files in a few seconds each for the rest of the app session.
@MainActor
final class AnalyzerRunner: ObservableObject {
    struct FileTask: Sendable {
        let path: String
        let bpmOverride: Double?
        let quick: Bool
        /// Delete an existing YAML first so the file is re-analyzed.
        let force: Bool
        /// Lite + Butter engine: onsets chosen by SRDP-lite, sent to the Python worker.
        var liteOnsets: [Double]? = nil
        /// Onset-tuner preview: the worker returns onsets and writes nothing.
        var previewID: UUID? = nil
        /// Optional log line after a successful write (e.g. sidecar replace note).
        var logNote: String? = nil
    }

    @Published private(set) var isRunning = false
    @Published private(set) var totalInBatch = 0
    @Published private(set) var completedInBatch = 0
    @Published private(set) var activeFileNames: [String] = []
    @Published private(set) var readyWorkers = 0
    @Published private(set) var startingWorkers = 0
    @Published private(set) var preparingRuntime = false
    @Published private(set) var log = ""
    @Published var runtimeMissing = false
    @Published var verboseLog = false

    /// How many files to process simultaneously (one worker process each).
    var maxWorkers = 1

    /// Called with the file path whenever a single file finishes.
    var onFileFinished: ((String) -> Void)?

    private var pending: [FileTask] = []
    private var workers: [Worker] = []
    private var nextWorkerID = 1
    private var runtime: AnalyzerRuntime?
    private var requestedWorkerCount = 0
    private var consecutiveStartupDeaths = 0
    private var fileTimeoutTasks: [Int: Task<Void, Never>] = [:]
    /// In-app lite jobs still running (Lite engine sidecars or Lite + Butter onset prep).
    private var liteJobs = 0
    /// Bumped on cancel so late lite results are ignored.
    private var liteGeneration = 0
    private var previewContinuations: [UUID: CheckedContinuation<[Double]?, Never>] = [:]
    private var liteBatchStart: Date?
    private var liteBatchFiles = 0

    private static let maxConsecutiveStartupDeaths = 3
    private static let fileTimeoutSeconds: UInt64 = 180

    private final class Worker {
        let id: Int
        let process: Process
        let stdinHandle: FileHandle
        var ready = false
        var currentTask: FileTask?
        var lineBuffer = ""

        init(id: Int, process: Process, stdinHandle: FileHandle) {
            self.id = id
            self.process = process
            self.stdinHandle = stdinHandle
        }
    }

    // MARK: - Public API

    /// True while the runtime is being prepared or workers are importing libraries.
    var showsAnalyzerStatus: Bool {
        isRunning || preparingRuntime || startingWorkers > 0
    }

    /// Pre-start one worker so a single-file analyze doesn't wait on library imports.
    /// More workers start only when a batch needs them.
    func warmUp() {
        ensureWorkers(count: 1)
    }

    func enqueue(files: [FileTask]) {
        guard !files.isEmpty else { return }
        let startingBatch = !isRunning
        if startingBatch {
            totalInBatch = 0
            completedInBatch = 0
            log = ""
            consecutiveStartupDeaths = 0
        }
        let fm = FileManager.default
        let writing = SidecarOwnership.Analyzer(engine: AnalysisSettings.engine)
        var work: [FileTask] = []
        for task in files {
            let yamlPath = task.path + ".yaml"
            let name = (task.path as NSString).lastPathComponent
            if task.force {
                if let previous = SidecarOwnership.peekAnalyzer(yamlPath: yamlPath), previous != writing {
                    var noted = task
                    noted.logNote = SidecarOwnership.replaceMessage(
                        fileName: name,
                        previous: previous,
                        writing: writing
                    )
                    work.append(noted)
                } else {
                    work.append(task)
                }
                continue
            }
            if fm.fileExists(atPath: yamlPath) {
                let existing = SidecarOwnership.peekAnalyzer(yamlPath: yamlPath) ?? .unknown
                appendLog(SidecarOwnership.skipMessage(fileName: name, existing: existing) + "\n")
                continue
            }
            work.append(task)
        }
        guard !work.isEmpty else { return }

        totalInBatch += work.count
        isRunning = true
        let full = work.filter { !$0.quick }
        pending.append(contentsOf: work.filter(\.quick))
        let density = AnalysisSettings.onsetDensity
        switch AnalysisSettings.engine {
        case .butter:
            pending.append(contentsOf: full)
        case .lite:
            runLite(full, writesSidecar: true) { task in
                let outcome = try LiteAnalyzer.writeSidecar(
                    path: task.path,
                    density: density,
                    force: task.force
                )
                switch outcome {
                case .skipped(let existing):
                    throw SidecarOwnership.SkipError(existing: existing)
                case .wrote:
                    return task
                }
            }
        case .liteButter:
            runLite(full, writesSidecar: false) { task in
                var prepared = task
                prepared.liteOnsets = try LiteAnalyzer.onsets(path: task.path, density: density)
                return prepared
            }
        }
        pump()
    }

    /// Butter onsets for `path` with the current scan mode and density, without writing a
    /// sidecar. Jumps the queue so the tuner stays responsive during a batch.
    func previewOnsets(path: String) async -> [Double]? {
        await withCheckedContinuation { continuation in
            let id = UUID()
            previewContinuations[id] = continuation
            pending.insert(FileTask(path: path, bpmOverride: nil, quick: false, force: false, previewID: id), at: 0)
            pump()
        }
    }

    func cancelAll() {
        for continuation in previewContinuations.values { continuation.resume(returning: nil) }
        previewContinuations.removeAll()
        liteGeneration += 1
        liteJobs = 0
        pending.removeAll()
        cancelAllTimeouts()
        for worker in workers {
            worker.process.terminationHandler = nil
            worker.process.terminate()
        }
        workers.removeAll()
        finishBatchIfIdle()
        updateCounts()
        ensureWorkers(count: 1)
    }

    // MARK: - In-app lite analysis

    /// Runs `job` for each task off the main actor, one per core. The Lite engine's
    /// job writes the sidecar (the file is then done); Lite + Butter's job returns the
    /// task with lite onsets attached, which then goes to a Python worker.
    private func runLite(_ tasks: [FileTask], writesSidecar: Bool,
                         job: @escaping @Sendable (FileTask) throws -> FileTask) {
        guard !tasks.isEmpty else { return }
        if liteJobs == 0 {
            liteBatchStart = Date()
            liteBatchFiles = 0
        }
        liteBatchFiles += tasks.count
        liteJobs += tasks.count
        let generation = liteGeneration
        let limit = max(1, ProcessInfo.processInfo.activeProcessorCount)
        Task.detached(priority: .userInitiated) { [weak self] in
            await withTaskGroup(of: (FileTask, Result<FileTask, Error>).self) { group in
                var next = 0
                func addNext() {
                    let task = tasks[next]
                    next += 1
                    group.addTask { (task, Result { try job(task) }) }
                }
                while next < min(limit, tasks.count) { addNext() }
                for await (task, result) in group {
                    await self?.liteFinished(task, result: result, writesSidecar: writesSidecar,
                                             generation: generation)
                    if next < tasks.count { addNext() }
                }
            }
        }
    }

    private func liteFinished(_ task: FileTask, result: Result<FileTask, Error>,
                              writesSidecar: Bool, generation: Int) {
        guard generation == liteGeneration else { return }
        liteJobs -= 1
        let name = (task.path as NSString).lastPathComponent
        switch (writesSidecar, result) {
        case (true, .success(let done)):
            if let note = done.logNote { appendLog(note + "\n") }
            completedInBatch += 1
            onFileFinished?(done.path)
        case (true, .failure(let error as SidecarOwnership.SkipError)):
            appendLog(SidecarOwnership.skipMessage(fileName: name, existing: error.existing) + "\n")
            completedInBatch += 1
        case (true, .failure(let error)):
            appendLog("[lite] ERROR: \(name): \(error.localizedDescription)\n")
            completedInBatch += 1
        case (false, .success(let prepared)):
            pending.append(prepared)
        case (false, .failure(let error)):
            appendLog("[lite] \(name): \(error.localizedDescription); using Butter onsets\n")
            pending.append(task)
        }
        if liteJobs == 0, let start = liteBatchStart {
            appendLog(String(format: "[lite] %d files in %.2fs\n", liteBatchFiles, Date().timeIntervalSince(start)))
            liteBatchStart = nil
        }
        updateCounts()
        pump()
    }

    // MARK: - Pool management

    /// Workers load heavy Python libraries on startup. Grow the pool one
    /// process at a time so we don't launch twenty imports at once.
    private func ensureWorkers(count: Int) {
        guard workers.count < count else { return }
        guard let runtime else {
            requestedWorkerCount = max(requestedWorkerCount, count)
            resolveRuntime()
            return
        }

        if workers.isEmpty {
            spawnWorker(runtime: runtime)
            return
        }

        if !workers.contains(where: \.ready) {
            // Still waiting for the first worker to finish importing.
            return
        }

        spawnWorker(runtime: runtime)
        updateCounts()
    }

    private func resolveRuntime() {
        guard !preparingRuntime else { return }
        preparingRuntime = true
        Task.detached(priority: .userInitiated) {
            let resolved = AnalyzerRuntime.prepared { message in
                Task { @MainActor [weak self] in self?.appendLog(message) }
            }
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.preparingRuntime = false
                guard let resolved else {
                    self.runtimeMissing = true
                    for continuation in self.previewContinuations.values { continuation.resume(returning: nil) }
                    self.previewContinuations.removeAll()
                    self.pending.removeAll()
                    self.finishBatchIfIdle()
                    return
                }
                self.runtime = resolved
                let wanted = max(self.requestedWorkerCount, 1)
                self.requestedWorkerCount = 0
                self.ensureWorkers(count: wanted)
                self.pump()
            }
        }
    }

    private func spawnWorker(runtime: AnalyzerRuntime) {
        let id = nextWorkerID
        nextWorkerID += 1

        let proc = Process()
        proc.executableURL = runtime.pythonURL
        proc.arguments = [runtime.workerURL.path]
        var env = ProcessInfo.processInfo.environment
        env["PYTHONUNBUFFERED"] = "1"
        // Bytecode and numba JIT caches live outside the signed bundle; without them every
        // worker recompiles librosa/scipy and re-JITs numba (~3× slower first file).
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ButterClassifier")
        env["PYTHONPYCACHEPREFIX"] = caches.appendingPathComponent("pycache").path
        env["NUMBA_CACHE_DIR"] = caches.appendingPathComponent("numba").path
        proc.environment = env

        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        proc.standardInput = stdinPipe
        proc.standardOutput = stdoutPipe
        proc.standardError = stdoutPipe

        let worker = Worker(id: id, process: proc, stdinHandle: stdinPipe.fileHandleForWriting)

        stdoutPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty, let text = String(data: data, encoding: .utf8) else { return }
            Task { @MainActor [weak self] in
                self?.consumeOutput(text, from: worker)
            }
        }

        proc.terminationHandler = { [weak self] _ in
            Task { @MainActor [weak self] in
                stdoutPipe.fileHandleForReading.readabilityHandler = nil
                self?.workerDied(worker)
            }
        }

        do {
            try proc.run()
            workers.append(worker)
            appendLog("[worker \(id)] starting (loading analyzer libraries — first load can take ~1 min)…\n")
        } catch {
            appendLog("[worker \(id)] failed to launch: \(error.localizedDescription)\n")
        }
    }

    private func workerDied(_ worker: Worker) {
        cancelTimeout(for: worker.id)
        workers.removeAll { $0 === worker }

        if let task = worker.currentTask {
            appendLog("[worker \(worker.id)] exited mid-file; requeueing \((task.path as NSString).lastPathComponent)\n")
            pending.insert(task, at: 0)
            consecutiveStartupDeaths = 0
        } else if worker.ready {
            appendLog("[worker \(worker.id)] exited\n")
            consecutiveStartupDeaths = 0
        } else {
            consecutiveStartupDeaths += 1
            appendLog("[worker \(worker.id)] exited before becoming ready (\(consecutiveStartupDeaths)/\(Self.maxConsecutiveStartupDeaths))\n")
            if consecutiveStartupDeaths >= Self.maxConsecutiveStartupDeaths {
                appendLog("Workers keep failing during startup. Falling back to 1 parallel worker — try Analyze again, or lower Files in Parallel.\n")
                maxWorkers = 1
                consecutiveStartupDeaths = 0
                for extra in workers where !extra.ready {
                    extra.process.terminationHandler = nil
                    extra.process.terminate()
                }
                workers.removeAll { !$0.ready }
            }
        }
        updateCounts()
        pump()
    }

    // MARK: - Scheduling

    private func pump() {
        guard !pending.isEmpty else {
            finishBatchIfIdle()
            return
        }

        let busy = workers.filter { $0.currentTask != nil }.count
        let wanted = min(maxWorkers, busy + pending.count)
        ensureWorkers(count: wanted)

        for worker in workers where worker.ready && worker.currentTask == nil {
            guard !pending.isEmpty else { break }
            assign(pending.removeFirst(), to: worker)
        }
        updateCounts()
    }

    private func assign(_ task: FileTask, to worker: Worker) {
        if let note = task.logNote {
            appendLog(note + "\n")
        }
        var request: [String: Any] = ["path": task.path, "force": task.force, "quick": task.quick]
        if let bpm = task.bpmOverride { request["bpm"] = bpm }
        request["density"] = AnalysisSettings.onsetDensity.rawValue
        request["onset_mode"] = AnalysisSettings.onsetMode.rawValue
        if let onsets = task.liteOnsets {
            request["onsets"] = onsets
            request["onset_mode"] = "lite"
        }
        if task.previewID != nil { request["onsets_only"] = true }
        guard let data = try? JSONSerialization.data(withJSONObject: request),
              var line = String(data: data, encoding: .utf8) else { return }
        line += "\n"
        worker.currentTask = task
        do {
            try worker.stdinHandle.write(contentsOf: Data(line.utf8))
            scheduleTimeout(for: worker, task: task)
        } catch {
            appendLog("[worker \(worker.id)] failed to send file: \(error.localizedDescription)\n")
            worker.currentTask = nil
            pending.insert(task, at: 0)
        }
    }

    private func scheduleTimeout(for worker: Worker, task: FileTask) {
        let workerID = worker.id
        let path = task.path
        fileTimeoutTasks[workerID]?.cancel()
        fileTimeoutTasks[workerID] = Task {
            try? await Task.sleep(nanoseconds: Self.fileTimeoutSeconds * 1_000_000_000)
            await MainActor.run { [weak self] in
                guard let self,
                      let w = self.workers.first(where: { $0.id == workerID }),
                      w.currentTask?.path == path else { return }
                self.appendLog("[worker \(workerID)] timed out on \((path as NSString).lastPathComponent); restarting worker\n")
                w.process.terminate()
            }
        }
    }

    private func cancelTimeout(for workerID: Int) {
        fileTimeoutTasks[workerID]?.cancel()
        fileTimeoutTasks[workerID] = nil
    }

    private func cancelAllTimeouts() {
        for task in fileTimeoutTasks.values { task.cancel() }
        fileTimeoutTasks.removeAll()
    }

    private func finishBatchIfIdle() {
        if pending.isEmpty && liteJobs == 0 && workers.allSatisfy({ $0.currentTask == nil }) {
            isRunning = false
        }
    }

    // MARK: - Worker output

    private func consumeOutput(_ text: String, from worker: Worker) {
        worker.lineBuffer += text
        while let newline = worker.lineBuffer.firstIndex(of: "\n") {
            let line = String(worker.lineBuffer[..<newline])
            worker.lineBuffer.removeSubrange(...newline)
            handleLine(line, from: worker)
        }
    }

    private func handleLine(_ line: String, from worker: Worker) {
        if line.hasPrefix("<<<BC_READY>>>") {
            worker.ready = true
            consecutiveStartupDeaths = 0
            appendLog("[worker \(worker.id)] ready\n")
            updateCounts()
            pump()
            return
        }
        if line.hasPrefix("<<<BC_DONE>>>") {
            cancelTimeout(for: worker.id)
            let payload = line.dropFirst("<<<BC_DONE>>>".count)
            var finishedPath = worker.currentTask?.path
            let parsed = payload.data(using: .utf8).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            if let id = worker.currentTask?.previewID {
                worker.currentTask = nil
                previewContinuations.removeValue(forKey: id)?.resume(returning: parsed?["onsets"] as? [Double])
                updateCounts()
                pump()
                return
            }
            if let obj = parsed {
                if let p = obj["path"] as? String { finishedPath = p }
                if let err = obj["error"] as? String {
                    appendLog("[worker \(worker.id)] ERROR: \(err)\n")
                }
            }
            worker.currentTask = nil
            completedInBatch += 1
            if let path = finishedPath {
                onFileFinished?(path)
            }
            updateCounts()
            pump()
            return
        }
        if shouldLogAnalyzerLine(line) {
            appendLog(line + "\n")
        }
    }

    /// Per-file analyzer output is very chatty and can flood the main thread,
    /// which stalls pipe reads and makes workers look stuck. Keep lifecycle
    /// messages always; include script lines only in verbose mode.
    private func shouldLogAnalyzerLine(_ line: String) -> Bool {
        if verboseLog { return true }
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { return false }
        if trimmed.hasPrefix("[worker") { return true }
        if trimmed.contains("Analyzer runtime") { return true }
        if trimmed.contains("ERROR") || trimmed.contains("Warning: skipping") { return true }
        if trimmed.contains("Failed to analyze") { return true }
        return false
    }

    private func updateCounts() {
        readyWorkers = workers.filter(\.ready).count
        startingWorkers = workers.count - readyWorkers
        activeFileNames = workers.compactMap { w in
            guard let task = w.currentTask, task.previewID == nil else { return nil }
            return (task.path as NSString).lastPathComponent
        }
        if pending.isEmpty && activeFileNames.isEmpty {
            finishBatchIfIdle()
        }
    }

    private func appendLog(_ text: String) {
        log += text
        if log.count > 200_000 {
            log = String(log.suffix(100_000))
        }
    }
}
