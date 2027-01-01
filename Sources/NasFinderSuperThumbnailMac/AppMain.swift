import AppKit
import Combine
import ImageIO
import SwiftUI

@main
struct NasFinderSuperThumbnailMacApp: App {
    @StateObject private var model: SuperThumbnailMacModel
    @StateObject private var helperCoordinator: NASHelperCoordinator
    @StateObject private var localCoordinator: LocalConversionCoordinator
    @StateObject private var updateController: UpdateController

    init() {
        // 저장한 테마를 첫 화면이 그려지기 전에 적용한다.
        _ = ByungkiThemeStore.shared
        // 업데이트 설치 보류 판단은 창 표시와 무관해야 하므로 앱 생성 시점에 작업 상태 관찰을 연결한다.
        let model = SuperThumbnailMacModel.shared
        let helper = NASHelperCoordinator()
        let local = LocalConversionCoordinator()
        let updater = UpdateController()
        updater.observeActivity(
            changes: [
                model.objectWillChange.map { _ in () }.eraseToAnyPublisher(),
                helper.objectWillChange.map { _ in () }.eraseToAnyPublisher(),
                local.objectWillChange.map { _ in () }.eraseToAnyPublisher()
            ],
            snapshot: { UpdateWorkActivity(model: model, helper: helper, local: local) }
        )
        _model = StateObject(wrappedValue: model)
        _helperCoordinator = StateObject(wrappedValue: helper)
        _localCoordinator = StateObject(wrappedValue: local)
        _updateController = StateObject(wrappedValue: updater)
    }

    var body: some Scene {
        WindowGroup {
            SuperThumbnailAppContainerView(
                model: model,
                helperCoordinator: helperCoordinator,
                localCoordinator: localCoordinator
            )
            .frame(minWidth: 760, minHeight: 650)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 900, height: 720)
        .commands {
            CommandGroup(after: .appInfo) {
                Toggle("업데이트 자동 다운로드", isOn: Binding(
                    get: { updateController.automaticDownloadEnabled },
                    set: updateController.setAutomaticDownloadEnabled
                ))
                Button("업데이트 확인…") {
                    updateController.checkForUpdates()
                }
                .disabled(!updateController.canCheckForUpdates)
                Button(UpdatePreferenceLogic.statusText(automaticDownloadEnabled: updateController.automaticDownloadEnabled)) {}
                    .disabled(true)
                if let installStatus = updateController.installStatusText {
                    Button(installStatus) {}
                        .disabled(true)
                }
            }
            CommandMenu("작업") {
                Toggle("동시 작업자 자동 조절", isOn: Binding(
                    get: { model.isAutoConcurrencyEnabled },
                    set: { model.setAutoConcurrencyEnabled($0) }
                ))
                Divider()
                Button("동시 작업자 늘리기") {
                    model.incrementRequestedWorkerCount()
                }
                .keyboardShortcut("]", modifiers: [.command, .option])
                .disabled(!model.canIncrementRequestedWorkerCount)
                Button("동시 작업자 줄이기") {
                    model.decrementRequestedWorkerCount()
                }
                .keyboardShortcut("[", modifiers: [.command, .option])
                .disabled(!model.canDecrementRequestedWorkerCount)
                Button(model.concurrencyMenuStatusText) {}
                    .disabled(true)
            }
        }
    }
}

/// Operational modes for the application.
enum SuperThumbnailAppMode: String, CaseIterable, Identifiable {
    case thumbnail = "수퍼썸네일 만들기"
    case nasHelper = "NAS 영상 변환 돕기"

    var id: String { rawValue }

    var visibleTitle: String {
        switch self {
        case .thumbnail:
            return "수퍼썸네일 만들기"
        case .nasHelper:
            return "영상 변환"
        }
    }
}

/// Root container wrapping existing Super Thumbnail generator and the native video conversion mode.
struct SuperThumbnailAppContainerView: View {
    @ObservedObject var model: SuperThumbnailMacModel
    @ObservedObject var helperCoordinator: NASHelperCoordinator
    @ObservedObject var localCoordinator: LocalConversionCoordinator
    @AppStorage("macSuperThumbnail.selectedMode") private var selectedMode: SuperThumbnailAppMode = .thumbnail
    @ObservedObject private var theme = ByungkiThemeStore.shared

    private var palette: ByungkiPalette { theme.palette }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 16) {
                Picker("모드", selection: $selectedMode) {
                    ForEach(SuperThumbnailAppMode.allCases) { mode in
                        Text(mode.visibleTitle).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .frame(width: 320)

                Spacer()

                if selectedMode == .thumbnail {
                    ByungkiThemeButton()
                }

                if selectedMode == .nasHelper {
                    if localCoordinator.isRunning {
                        HStack(spacing: 6) {
                            Circle()
                                .fill(Color.green)
                                .frame(width: 7, height: 7)
                            Text("영상 처리 중 (\(localCoordinator.counters.inProgressCount)개)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    } else if helperCoordinator.runState.isRunning {
                        HStack(spacing: 6) {
                            Circle()
                                .fill(palette.warn)
                                .frame(width: 7, height: 7)
                            Text(helperCoordinator.activeAttemptDetails.isEmpty ? "영상 준비 중" : "영상 처리 중")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .padding(.horizontal, 28)
            .padding(.top, 12)
            .padding(.bottom, 10)
            .background(palette.bg)

            Divider()

            switch selectedMode {
            case .thumbnail:
                SuperThumbnailMacView(model: model)
            case .nasHelper:
                VideoConversionView(coordinator: localCoordinator, helperCoordinator: helperCoordinator)
            }
        }
        .byungkiThemed(palette)
        .background(palette.bg)
    }
}

@MainActor
final class SuperThumbnailMacModel: ObservableObject {
    static let shared = SuperThumbnailMacModel(restoreInBackground: true)

    @Published var selectedFolder: URL?
    @Published var isRunning = false
    @Published var isPaused = false
    @Published var hasPendingResume = false
    @Published var cleanupPhase: VaultCleanupPhase = .idle
    @Published var discoveryPhase: MediaDiscoveryPhase = .idle
    /// Live folder/file tallies while `discoveryPhase` is active; holds the
    /// final tally once discovery finishes.
    @Published private(set) var discoveryCounts = MediaDiscoveryCounts.zero
    @Published var totalCount = 0
    @Published var completedCount = 0
    @Published var generatedCount = 0
    @Published var cachedCount = 0
    @Published var failedCount = 0
    @Published var currentName = "Finder에서 NAS 또는 미디어 폴더를 선택하세요."
    @Published var status = ""
    @Published var totalSourceBytes: Int64 = 0
    @Published var checkedSourceBytes: Int64 = 0
    @Published var thumbnailBytes: Int64 = 0
    @Published var averageSecondsPerItem = 0.0
    @Published var previewItems: [SuperThumbnailMacPreviewItem] = []
    @Published var jobs: [SuperThumbnailJob] = []
    @Published var activeJobID: UUID? = nil
    /// User-facing concurrency settings (Auto flag + requested worker number). Persisted on every change.
    @Published private(set) var concurrencySettings: SuperThumbnailConcurrencySettings = .defaultSettings()
    /// Current system thermal state, kept up to date via `ProcessInfo.thermalStateDidChangeNotification`.
    @Published private(set) var thermalState: ProcessInfo.ThermalState = ProcessInfo.processInfo.thermalState
    /// Number of file/folder items currently being processed by the active job.
    @Published private(set) var activeWorkerCount = 0

    /// Wakes the running scheduler whenever the effective worker limit may have changed.
    let limitSignal = SuperThumbnailWorkerLimitSignal()

    private var task: Task<Void, Never>?
    /// Bumped whenever a job starts discovery so progress reports that were
    /// still in flight for an earlier (finished or cancelled) run are ignored.
    private var discoveryRunID: UInt64 = 0
    private var thermalObserver: NSObjectProtocol?
    private let workerID = "mac-\(UUID().uuidString)"
    private let defaults: UserDefaults

    var progress: Double {
        totalCount > 0 ? Double(completedCount) / Double(totalCount) : 0
    }

    var estimatedRemainingText: String {
        guard isRunning, completedCount > 0, averageSecondsPerItem > 0 else { return "계산 중" }
        let seconds = Int(Double(max(totalCount - completedCount, 0)) * averageSecondsPerItem)
        if seconds >= 3_600 {
            return "약 \(seconds / 3_600)시간 \((seconds % 3_600) / 60)분"
        }
        if seconds >= 60 { return "약 \(seconds / 60)분" }
        return "약 \(seconds)초"
    }

    var checkedDataText: String { byteText(checkedSourceBytes) + " / " + byteText(totalSourceBytes) }
    var thumbnailDataText: String { byteText(thumbnailBytes) }

    init(defaults: UserDefaults = .standard, restoreInBackground: Bool = false) {
        self.defaults = defaults
        restoreConcurrencySettings()
        restoreLastFolder(inBackground: restoreInBackground)
        observeThermalState()
    }

    deinit {
        if let thermalObserver {
            NotificationCenter.default.removeObserver(thermalObserver)
        }
    }

    /// Loads the stored settings, migrating the legacy `concurrencyPreference` picker value if needed.
    private func restoreConcurrencySettings() {
        concurrencySettings = SuperThumbnailConcurrencyPersistence.load(from: defaults)
    }

    // MARK: - Concurrency controls

    var isAutoConcurrencyEnabled: Bool { concurrencySettings.isAutoEnabled }
    var requestedWorkerCount: Int { concurrencySettings.requestedWorkerCount }

    var canIncrementRequestedWorkerCount: Bool {
        requestedWorkerCount < SuperThumbnailConcurrencyPolicy.supportedWorkerRange.upperBound
    }

    var canDecrementRequestedWorkerCount: Bool {
        requestedWorkerCount > SuperThumbnailConcurrencyPolicy.supportedWorkerRange.lowerBound
    }

    /// Applies immediately to the running job: in-flight items finish normally, the new limit
    /// governs the next item start (raising it starts queued items right away). Persists at once.
    func setConcurrencySettings(_ settings: SuperThumbnailConcurrencySettings) {
        guard settings != concurrencySettings else { return }
        concurrencySettings = settings
        SuperThumbnailConcurrencyPersistence.save(settings, to: defaults)
        limitSignal.notifyChanged()
    }

    func setAutoConcurrencyEnabled(_ isEnabled: Bool) {
        var settings = concurrencySettings
        settings.isAutoEnabled = isEnabled
        setConcurrencySettings(settings)
    }

    /// Sets only the requested number (clamped to the supported range); the Auto flag is untouched.
    func setRequestedWorkerCount(_ count: Int) {
        setConcurrencySettings(
            SuperThumbnailConcurrencySettings(
                isAutoEnabled: concurrencySettings.isAutoEnabled,
                requestedWorkerCount: count
            )
        )
    }

    func incrementRequestedWorkerCount() {
        setRequestedWorkerCount(requestedWorkerCount + 1)
    }

    func decrementRequestedWorkerCount() {
        setRequestedWorkerCount(requestedWorkerCount - 1)
    }

    /// Status line for the command menu (disabled item), e.g. "현재 6개 · 발열로 3개 적용".
    var concurrencyMenuStatusText: String {
        let effective = effectiveWorkerLimit()
        var text = "요청 \(requestedWorkerCount)개 · 폴더 \(effectiveFolderWorkerLimit())개"
        if isReducedByThermalPressure {
            text += " · 발열로 \(effective)개 적용"
        }
        if isRunning {
            text += " · 실행 \(activeWorkerCount)개"
        }
        return text
    }

    private func observeThermalState() {
        thermalObserver = NotificationCenter.default.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            let state = ProcessInfo.processInfo.thermalState
            Task { @MainActor in
                self.updateThermalState(state)
            }
        }
    }

    /// Updates the thermal input of the concurrency policy. The running scheduler re-evaluates its
    /// limit on the next start and is woken up so recovery (e.g. serious → nominal) raises the
    /// worker count back to the auto/explicit ceiling without waiting for a completion.
    func updateThermalState(_ state: ProcessInfo.ThermalState) {
        guard state != thermalState else { return }
        thermalState = state
        limitSignal.notifyChanged()
    }

    /// Effective item-level (file) worker limit under the current settings and thermal state.
    /// Storage type (NAS/local) does not change the limit.
    func effectiveWorkerLimit() -> Int {
        SuperThumbnailConcurrencyPolicy.effectiveWorkerLimit(
            settings: concurrencySettings,
            thermalState: thermalState
        )
    }

    /// Effective folder-level worker limit: half of the effective file limit (remainder dropped), minimum 1.
    func effectiveFolderWorkerLimit() -> Int {
        SuperThumbnailConcurrencyPolicy.effectiveFolderWorkerLimit(
            settings: concurrencySettings,
            thermalState: thermalState
        )
    }

    var isThermalThrottled: Bool {
        SuperThumbnailConcurrencyPolicy.isThermalThrottled(thermalState: thermalState)
    }

    /// True only when the thermal state actually lowers the effective limit below the requested number.
    var isReducedByThermalPressure: Bool {
        SuperThumbnailConcurrencyPolicy.isReducedByThermalPressure(
            settings: concurrencySettings,
            thermalState: thermalState
        )
    }

    private func restoreLastFolder(inBackground: Bool) {
        guard let path = defaults.string(forKey: "lastSelectedFolder") else { return }
        let url = URL(fileURLWithPath: path, isDirectory: true)
        // A disconnected WebDAV mount can block even a single stat indefinitely.
        if inBackground {
            DispatchQueue.global(qos: .utility).async { [weak self] in
                guard FileManager.default.fileExists(atPath: path) else { return }
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.selectedFolder == nil, self.jobs.isEmpty, !self.isRunning,
                          self.defaults.string(forKey: "lastSelectedFolder") == path else { return }
                    self.applyRestoredFolder(url)
                }
            }
        } else if FileManager.default.fileExists(atPath: path) {
            applyRestoredFolder(url)
        }
    }

    private func applyRestoredFolder(_ url: URL) {
        selectedFolder = url
        hasPendingResume = true
        currentName = "‘\(url.lastPathComponent)’ 폴더를 다시 선택했습니다."
        if jobs.isEmpty {
            jobs.append(SuperThumbnailJob(folderURL: url, status: .queued))
        }
        refreshPreviews()
    }

    func chooseFolder() {
        let panel = NSOpenPanel()
        panel.title = "수퍼썸네일을 만들 폴더 선택"
        panel.message = "Finder에 연결된 NAS 폴더나 Mac의 미디어 폴더를 선택하세요. 여러 폴더를 선택할 수 있습니다."
        panel.prompt = "이 폴더 선택"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        guard panel.runModal() == .OK else { return }
        let urls = panel.urls
        guard !urls.isEmpty else { return }

        if urls.count == 1, let singleURL = urls.first {
            setOrEnqueueFolder(singleURL)
        } else {
            for url in urls {
                enqueueFolder(url)
            }
        }
    }

    func setOrEnqueueFolder(_ url: URL) {
        selectedFolder = url
        defaults.set(url.path, forKey: "lastSelectedFolder")
        hasPendingResume = true
        currentName = "‘\(url.lastPathComponent)’ 폴더를 처리할 준비가 됐습니다."
        status = ""
        cleanupPhase = .idle
        discoveryPhase = .idle
        refreshPreviews()

        if jobs.isEmpty {
            jobs.append(SuperThumbnailJob(folderURL: url, status: .queued))
        } else if !isRunning, jobs.count == 1, jobs[0].status.isTerminal || jobs[0].status == .queued {
            jobs[0] = SuperThumbnailJob(folderURL: url, status: .queued)
        } else if !jobs.contains(where: { $0.folderURL.standardizedFileURL == url.standardizedFileURL && !$0.status.isTerminal }) {
            jobs.append(SuperThumbnailJob(folderURL: url, status: .queued))
        }
    }

    func enqueueFolder(_ url: URL, isFresh: Bool = false) {
        if selectedFolder == nil {
            selectedFolder = url
            defaults.set(url.path, forKey: "lastSelectedFolder")
            hasPendingResume = true
            currentName = "‘\(url.lastPathComponent)’ 폴더를 처리할 준비가 됐습니다."
            refreshPreviews()
        }
        if !jobs.contains(where: { $0.folderURL.standardizedFileURL == url.standardizedFileURL && !$0.status.isTerminal }) {
            jobs.append(SuperThumbnailJob(folderURL: url, isFresh: isFresh, status: .queued))
        }
    }

    func removeJob(id: UUID) {
        guard let index = jobs.firstIndex(where: { $0.id == id }) else { return }
        if jobs[index].id == activeJobID && isRunning {
            cancel()
        }
        jobs.remove(at: index)
    }

    func clearCompletedJobs() {
        jobs.removeAll(where: { $0.status.isTerminal && $0.id != activeJobID })
    }

    func selectJob(_ job: SuperThumbnailJob) {
        selectedFolder = job.folderURL
        refreshPreviews()
    }

    func refreshPreviews() {
        guard let root = selectedFolder else {
            previewItems = []
            return
        }
        Task { [weak self] in
            let items = await Task.detached(priority: .utility) {
                VaultProcessor.discoverExistingPreviews(in: root)
            }.value
            guard let self else { return }
            guard self.selectedFolder?.standardizedFileURL == root.standardizedFileURL else { return }
            self.previewItems = items
        }
    }

    func start() {
        runQueue(freshOverride: false)
    }

    func startFresh() {
        runQueue(freshOverride: true)
    }

    private func runQueue(freshOverride: Bool) {
        guard !isRunning else { return }

        // If jobs is empty but selectedFolder exists, populate single job
        if let root = selectedFolder, jobs.isEmpty {
            jobs.append(SuperThumbnailJob(folderURL: root, isFresh: freshOverride, status: .queued))
        } else if let root = selectedFolder, !jobs.contains(where: { !$0.status.isTerminal }) {
            jobs.append(SuperThumbnailJob(folderURL: root, isFresh: freshOverride, status: .queued))
        }

        if freshOverride {
            if let targetIdx = jobs.firstIndex(where: { $0.folderURL.standardizedFileURL == selectedFolder?.standardizedFileURL && !$0.status.isTerminal }) {
                jobs[targetIdx].isFresh = true
            } else if let firstQueued = jobs.firstIndex(where: { $0.status == .queued }) {
                jobs[firstQueued].isFresh = true
            }
        }

        guard jobs.contains(where: { $0.status == .queued || $0.status == .paused }) else { return }

        isRunning = true
        isPaused = false
        hasPendingResume = true
        let worker = workerID

        task = Task { [weak self] in
            guard let self else { return }
            await self.executeQueue(worker: worker)
        }
    }

    private func executeQueue(worker: String) async {
        while isRunning {
            guard let jobIndex = jobs.firstIndex(where: { $0.status == .queued || $0.status == .paused }) else {
                break
            }

            var job = jobs[jobIndex]
            let root = job.folderURL
            selectedFolder = root
            activeJobID = job.id
            job.status = .running
            jobs[jobIndex] = job

            resetProgress()
            if job.isFresh {
                previewItems.removeAll()
            } else {
                refreshPreviews()
            }

            status = job.isFresh ? "기존 .NasFinder-Vault 보관본을 정리하는 중…" : "사진과 영상을 찾는 중…"

            do {
                // 1. Fresh Cleanup Phase if requested
                if job.isFresh {
                    cleanupPhase = .discovering
                    currentName = "기존 보관본을 정리하는 중입니다."
                    let discovery = Task.detached(priority: .userInitiated) {
                        try VaultProcessor.discoverVaultDirectories(in: root)
                    }
                    let vaults = try await withTaskCancellationHandler {
                        try await discovery.value
                    } onCancel: {
                        discovery.cancel()
                    }
                    try Task.checkCancellation()

                    cleanupPhase = .removing(completed: 0, total: vaults.count)
                    var removedCount = 0
                    for vault in vaults {
                        try Task.checkCancellation()
                        let removed = try await Task.detached(priority: .userInitiated) {
                            try VaultProcessor.removeVaultDirectory(at: vault, within: root)
                        }.value
                        if removed {
                            removedCount += 1
                            cleanupPhase = .removing(completed: removedCount, total: vaults.count)
                        }
                    }
                    try Task.checkCancellation()
                    cleanupPhase = .idle
                    status = "기존 보관본 \(removedCount)개 정리 완료. 사진과 영상을 찾는 중…"
                }

                // 2. Discovery Phase
                discoveryRunID &+= 1
                let runID = discoveryRunID
                discoveryCounts = .zero
                discoveryPhase = .discoveringFiles
                currentName = "사진과 영상을 찾는 중입니다."
                let reportFiles = makeDiscoveryProgressHandler(phase: .discoveringFiles, runID: runID)
                let mediaDiscovery = Task.detached(priority: .userInitiated) {
                    try VaultProcessor.discoverMedia(in: root, onProgress: reportFiles)
                }
                let files = try await withTaskCancellationHandler {
                    try await mediaDiscovery.value
                } onCancel: {
                    mediaDiscovery.cancel()
                }
                try Task.checkCancellation()
                discoveryCounts.fileCount = files.count

                discoveryPhase = .discoveringFolders
                let reportFolders = makeDiscoveryProgressHandler(phase: .discoveringFolders, runID: runID)
                let folderDiscovery = Task.detached(priority: .userInitiated) {
                    try VaultProcessor.discoverFolders(in: root, onProgress: reportFolders)
                }
                let folders = try await withTaskCancellationHandler {
                    try await folderDiscovery.value
                } onCancel: {
                    folderDiscovery.cancel()
                }
                try Task.checkCancellation()
                discoveryCounts = MediaDiscoveryCounts(folderCount: folders.count, fileCount: files.count)
                discoveryPhase = .idle

                totalCount = files.count + folders.count
                totalSourceBytes = files.reduce(0) { $0 + $1.size }

                if let idx = self.jobs.firstIndex(where: { $0.id == job.id }) {
                    self.jobs[idx].totalCount = totalCount
                }

                if files.isEmpty && folders.isEmpty {
                    status = "이 폴더에서 지원되는 사진이나 영상을 찾지 못했습니다."
                    currentName = ""
                    hasPendingResume = false
                    if let idx = self.jobs.firstIndex(where: { $0.id == job.id }) {
                        self.jobs[idx].status = .completed
                        self.jobs[idx].statusMessage = status
                    }
                    continue
                }

                _ = try await Task.detached(priority: .utility) {
                    try VaultProcessor.registerWorker(worker, root: root)
                }.value
                status = "파일 \(files.count)개와 폴더 \(folders.count)개의 수퍼썸네일을 확인합니다."

                let started = Date()

                // 3. Process Media Files with Bounded Structured Concurrency
                await self.processMediaFilesBounded(
                    files: files,
                    worker: worker,
                    started: started,
                    jobID: job.id
                )
                try Task.checkCancellation()

                // 4. Process Folders Deepest-First by Depth Barriers
                var folderGeneratedCount = 0
                var folderEmptyCount = 0
                var folderFailedCount = 0
                let folderTileCache = FolderSheetTileCache()
                let depthGroups = FolderDepthGrouping.groupDeepestFirst(folders: folders)

                await self.processFolderDepthGroupsBounded(
                    depthGroups: depthGroups,
                    worker: worker,
                    tileCache: folderTileCache,
                    started: started,
                    jobID: job.id,
                    folderGeneratedCount: &folderGeneratedCount,
                    folderEmptyCount: &folderEmptyCount,
                    folderFailedCount: &folderFailedCount
                )
                try Task.checkCancellation()

                let finalStatus = "완료: 새로 생성 \(generatedCount)개 · 기존/다른 기기 \(cachedCount)개 · 실패 \(failedCount)개"
                    + " · 폴더 생성 \(folderGeneratedCount)개 · 빈 폴더 \(folderEmptyCount)개"
                    + (folderFailedCount > 0 ? " · 폴더 실패 \(folderFailedCount)개" : "")
                status = finalStatus
                currentName = "처리가 완료되었습니다."
                hasPendingResume = false

                if let idx = self.jobs.firstIndex(where: { $0.id == job.id }) {
                    self.jobs[idx].status = .completed
                    self.jobs[idx].completedCount = completedCount
                    self.jobs[idx].generatedCount = generatedCount
                    self.jobs[idx].cachedCount = cachedCount
                    self.jobs[idx].failedCount = failedCount
                    self.jobs[idx].statusMessage = finalStatus
                }
            } catch is CancellationError {
                status = "작업을 중단했습니다. 다음 실행에서 이어서 확인할 수 있습니다."
                refreshPreviews()
                if let idx = self.jobs.firstIndex(where: { $0.id == job.id }) {
                    self.jobs[idx].status = .cancelled
                    self.jobs[idx].statusMessage = status
                    self.jobs[idx].completedCount = completedCount
                }
                break
            } catch {
                status = "시작하지 못했습니다: \(error.localizedDescription)"
                refreshPreviews()
                if let idx = self.jobs.firstIndex(where: { $0.id == job.id }) {
                    self.jobs[idx].status = .failed(error.localizedDescription)
                    self.jobs[idx].statusMessage = status
                }
            }
        }

        cleanupPhase = .idle
        discoveryPhase = .idle
        isRunning = false
        isPaused = false
        activeJobID = nil
        activeWorkerCount = 0
        task = nil
    }

    private func processMediaFilesBounded(
        files: [MediaFile],
        worker: String,
        started: Date,
        jobID: UUID
    ) async {
        guard !files.isEmpty else { return }

        await SuperThumbnailDynamicScheduler.run(
            items: files,
            signal: limitSignal,
            limit: { self.effectiveWorkerLimit() },
            isPaused: { self.isPaused },
            onInFlightChange: { self.activeWorkerCount = $0 },
            work: { file in
                await VaultProcessor.processMediaItem(file, workerID: worker)
            },
            onOutcome: { outcome in
                self.applyFileOutcome(outcome, started: started, jobID: jobID)
            }
        )
    }

    private func applyFileOutcome(
        _ outcome: MediaFileProcessingOutcome,
        started: Date,
        jobID: UUID
    ) {
        let file = outcome.file
        currentName = file.url.lastPathComponent
        switch outcome.result {
        case .success(let result):
            generatedCount += result.generated ? 1 : 0
            cachedCount += result.alreadyCached ? 1 : 0
            thumbnailBytes += result.thumbnailBytes
            if let preview = outcome.previewItem {
                addPreviewItem(preview, isNewlyGenerated: result.generated)
            }
        case .failure(let error):
            if !(error is CancellationError) {
                failedCount += 1
            }
        }
        completedCount += 1
        checkedSourceBytes += file.size
        averageSecondsPerItem = Date().timeIntervalSince(started) / Double(completedCount)

        if let idx = self.jobs.firstIndex(where: { $0.id == jobID }) {
            self.jobs[idx].completedCount = completedCount
            self.jobs[idx].generatedCount = generatedCount
            self.jobs[idx].cachedCount = cachedCount
            self.jobs[idx].failedCount = failedCount
        }
    }

    private func processFolderDepthGroupsBounded(
        depthGroups: [[FolderEntry]],
        worker: String,
        tileCache: FolderSheetTileCache,
        started: Date,
        jobID: UUID,
        folderGeneratedCount: inout Int,
        folderEmptyCount: inout Int,
        folderFailedCount: inout Int
    ) async {
        for depthGroup in depthGroups {
            if Task.isCancelled { break }
            while isPaused && !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(200))
            }
            if Task.isCancelled { break }

            // Depth groups are barriers: the next (shallower) group only starts after this one
            // finishes, so parent sheets always see finished child sheets.
            await SuperThumbnailDynamicScheduler.run(
                items: depthGroup,
                signal: limitSignal,
                limit: { self.effectiveFolderWorkerLimit() },
                isPaused: { self.isPaused },
                onInFlightChange: { self.activeWorkerCount = $0 },
                work: { folder in
                    await VaultProcessor.processFolderItem(
                        folder,
                        workerID: worker,
                        tileCache: tileCache
                    )
                },
                onOutcome: { outcome in
                    self.applyFolderOutcome(
                        outcome,
                        started: started,
                        jobID: jobID,
                        folderGeneratedCount: &folderGeneratedCount,
                        folderEmptyCount: &folderEmptyCount,
                        folderFailedCount: &folderFailedCount
                    )
                }
            )
        }
    }

    private func applyFolderOutcome(
        _ outcome: FolderProcessingOutcome,
        started: Date,
        jobID: UUID,
        folderGeneratedCount: inout Int,
        folderEmptyCount: inout Int,
        folderFailedCount: inout Int
    ) {
        let folder = outcome.folder
        currentName = "폴더 · \(folder.url.lastPathComponent)"
        switch outcome.result {
        case .success(let result):
            switch result.state {
            case .generated:
                generatedCount += 1
                folderGeneratedCount += 1
                thumbnailBytes += result.thumbnailBytes
                if let preview = outcome.previewItem {
                    addPreviewItem(preview, isNewlyGenerated: true)
                }
            case .emptyIndexed:
                cachedCount += 1
                folderEmptyCount += 1
            }
        case .failure(let error):
            if !(error is CancellationError) {
                failedCount += 1
                folderFailedCount += 1
            }
        }
        completedCount += 1
        averageSecondsPerItem = Date().timeIntervalSince(started) / Double(completedCount)

        if let idx = self.jobs.firstIndex(where: { $0.id == jobID }) {
            self.jobs[idx].completedCount = completedCount
            self.jobs[idx].generatedCount = generatedCount
            self.jobs[idx].cachedCount = cachedCount
            self.jobs[idx].failedCount = failedCount
        }
    }

    /// Builds the callback handed to a discovery pass. It is invoked on the
    /// enumeration thread (already throttled there) and hops to the main
    /// actor once per delivered tally.
    private func makeDiscoveryProgressHandler(
        phase: MediaDiscoveryPhase,
        runID: UInt64
    ) -> MediaDiscoveryProgressHandler {
        { [weak self] counts in
            Task { @MainActor in
                self?.applyDiscoveryProgress(counts, phase: phase, runID: runID)
            }
        }
    }

    /// Applies a throttled tally from a discovery pass. Reports are dropped
    /// when they belong to another run or a phase that already ended, and
    /// merged with `max` so the display never moves backwards within a run
    /// (the folder pass reports `fileCount == 0`, which leaves the file total
    /// from the file pass untouched).
    private func applyDiscoveryProgress(
        _ counts: MediaDiscoveryCounts,
        phase: MediaDiscoveryPhase,
        runID: UInt64
    ) {
        guard runID == discoveryRunID, discoveryPhase == phase else { return }
        let merged = discoveryCounts.merging(counts)
        if merged != discoveryCounts {
            discoveryCounts = merged
        }
    }

    private func addPreviewItem(_ item: SuperThumbnailMacPreviewItem, isNewlyGenerated: Bool) {
        previewItems = SuperThumbnailPreviewOrdering.prepending(
            item,
            to: previewItems,
            promotesExisting: isNewlyGenerated
        )
    }

    /// Pauses or resumes the active queue execution and updates the active nonterminal job's status.
    func togglePause() {
        guard isRunning else { return }
        isPaused.toggle()
        if let targetIndex = (activeJobID.flatMap { id in jobs.firstIndex(where: { $0.id == id && !$0.status.isTerminal }) }
            ?? jobs.firstIndex(where: { isPaused ? $0.status == .running : $0.status == .paused })) {
            jobs[targetIndex].status = isPaused ? .paused : .running
        }
        status = isPaused
            ? "일시정지했습니다. ‘계속’을 누르면 현재 위치부터 이어갑니다."
            : "작업을 계속합니다…"
    }

    func cancel() {
        guard isRunning else { return }
        status = "현재 파일을 정리한 뒤 중단합니다…"
        task?.cancel()
    }

    private func resetProgress() {
        cleanupPhase = .idle
        discoveryPhase = .idle
        discoveryCounts = .zero
        totalCount = 0
        completedCount = 0
        generatedCount = 0
        cachedCount = 0
        failedCount = 0
        totalSourceBytes = 0
        checkedSourceBytes = 0
        thumbnailBytes = 0
        averageSecondsPerItem = 0
        activeWorkerCount = 0
    }

    private func byteText(_ value: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter.string(fromByteCount: value)
    }
}

struct SuperThumbnailMacView: View {
    @ObservedObject var model: SuperThumbnailMacModel
    @State private var isConfirmingFresh = false
    @AppStorage("macSuperThumbnail.isPreviewExpanded") private var isPreviewExpanded = true
    /// Persisted strip height chosen with the resize handle (points).
    @AppStorage("macSuperThumbnail.previewHeight") private var storedPreviewHeight =
        Double(SuperThumbnailPreviewSizing.defaultHeight)
    @State private var dragStartHeight: CGFloat?
    @State private var isHoveringResizeHandle = false
    @FocusState private var isResizeHandleFocused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var theme = ByungkiThemeStore.shared

    private var palette: ByungkiPalette { theme.palette }

    private var cardBackground: some View {
        RoundedRectangle(cornerRadius: 16)
            .fill(palette.card)
            .overlay(RoundedRectangle(cornerRadius: 16).stroke(palette.border, lineWidth: 1))
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            GeometryReader { geometry in
                ScrollView {
                    VStack(spacing: 18) {
                        folderCard
                        if model.jobs.count > 1 {
                            queueCard
                        }
                        if model.cleanupPhase.isActive {
                            cleanupCard
                        } else if model.discoveryPhase.isActive {
                            discoveryCard
                        } else {
                            progressCard
                        }
                        previewCard(availableHeight: geometry.size.height)
                    }
                    .padding(28)
                }
            }
            footer
        }
        .byungkiThemed(palette)
        .background(palette.bg)
        .alert("수퍼썸네일을 처음부터 다시 만들까요?", isPresented: $isConfirmingFresh) {
            Button("새로하기", role: .destructive) {
                model.startFresh()
            }
            Button("취소", role: .cancel) {}
        } message: {
            Text("선택한 폴더와 모든 하위 폴더의 .NasFinder-Vault 보관본만 삭제하고 처음부터 다시 만듭니다. 원본 사진과 영상은 삭제되지 않습니다.")
        }
    }

    /// Live status next to the −/+ controls. Kept separate from the controls themselves so state
    /// updates only re-render this text and never the buttons' identity/focus.
    private var concurrencySummaryText: String {
        var parts: [String] = ["폴더 \(model.effectiveFolderWorkerLimit())개"]
        if model.isReducedByThermalPressure {
            parts.append("발열로 \(model.effectiveWorkerLimit())개 적용")
        }
        if model.isRunning {
            parts.append("실행 \(model.activeWorkerCount)개")
        }
        return parts.joined(separator: " · ")
    }

    private var concurrencyHelpText: String {
        "동시 처리 작업자 수입니다. −/+로 원하는 개수를 정하고(1~\(SuperThumbnailConcurrencyPolicy.supportedWorkerRange.upperBound)개), "
            + "‘자동’을 켜면 여유가 있을 때는 그 개수를 그대로 쓰고 발열이 심하면 절반으로, 위험 수준이면 1개로 줄였다가 식으면 다시 늘립니다. "
            + "‘자동’을 끄면 위험 수준 발열(1개)을 제외하고 정한 개수를 그대로 씁니다. "
            + "폴더 처리는 파일 동시 수의 절반(최소 1개)입니다. 실행 중에 바꾸면 이미 시작한 항목은 끝까지 처리하고 다음 항목부터 적용됩니다."
    }

    private var concurrencyControls: some View {
        HStack(spacing: 10) {
            Toggle("자동", isOn: Binding(
                get: { model.isAutoConcurrencyEnabled },
                set: { model.setAutoConcurrencyEnabled($0) }
            ))
            .toggleStyle(.checkbox)
            .accessibilityLabel("동시 작업자 자동 조절")

            HStack(spacing: 4) {
                Button {
                    model.decrementRequestedWorkerCount()
                } label: {
                    Image(systemName: "minus")
                        .frame(width: 14, height: 14)
                }
                .disabled(!model.canDecrementRequestedWorkerCount)
                .accessibilityLabel("동시 작업자 줄이기")

                Text("\(model.requestedWorkerCount)개")
                    .font(.body.monospacedDigit())
                    .frame(minWidth: 34)
                    .accessibilityLabel("요청 동시 작업자 \(model.requestedWorkerCount)개")

                Button {
                    model.incrementRequestedWorkerCount()
                } label: {
                    Image(systemName: "plus")
                        .frame(width: 14, height: 14)
                }
                .disabled(!model.canIncrementRequestedWorkerCount)
                .accessibilityLabel("동시 작업자 늘리기")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)

            Text(concurrencySummaryText)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .background(palette.surface, in: RoundedRectangle(cornerRadius: 8))
        .fixedSize()
        .help(concurrencyHelpText)
    }

    private var header: some View {
        HStack(spacing: 14) {
            Image(systemName: "sparkles.rectangle.stack")
                .font(.system(size: 28, weight: .semibold))
                .foregroundStyle(palette.accent)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text("NasFinder").font(.title2.bold())
                Text("Super Thumbnail for Mac").foregroundStyle(.secondary)
            }
            Spacer()
            Image(systemName: "cpu")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            concurrencyControls
        }
        .padding(.horizontal, 28)
        .padding(.vertical, 22)
        .background(palette.card)
    }

    private var folderCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("작업 폴더", systemImage: "folder.fill").font(.headline)
            HStack {
                VStack(alignment: .leading, spacing: 5) {
                    Text(model.selectedFolder?.path ?? "선택된 폴더 없음")
                        .lineLimit(2)
                        .textSelection(.enabled)
                    Text("Finder에 마운트된 NAS 폴더나 Mac의 미디어 폴더를 선택할 수 있습니다.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("폴더 선택", action: model.chooseFolder)
                    .disabled(model.isRunning)
                    .accessibilityLabel("작업 폴더 선택")
            }
        }
        .padding(20)
        .background(cardBackground)
    }

    private var queueCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label("작업 대기열 (\(model.jobs.count))", systemImage: "list.bullet.rectangle.fill")
                    .font(.headline)
                Spacer()
                if model.jobs.contains(where: { $0.status.isTerminal }) {
                    Button("완료 항목 정리", action: model.clearCompletedJobs)
                        .font(.caption)
                        .buttonStyle(.borderless)
                        .disabled(model.isRunning)
                }
            }
            VStack(spacing: 8) {
                ForEach(model.jobs) { job in
                    jobRow(job)
                }
            }
        }
        .padding(20)
        .background(cardBackground)
    }

    private func jobRow(_ job: SuperThumbnailJob) -> some View {
        let isActive = job.id == model.activeJobID && model.isRunning
        let isSelected = job.folderURL.standardizedFileURL == model.selectedFolder?.standardizedFileURL
        return HStack(spacing: 12) {
            Image(systemName: job.isFresh ? "sparkles.rectangle.stack" : "folder.fill")
                .foregroundStyle(isActive ? palette.accent : palette.text2)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(job.folderName)
                        .font(.subheadline.weight(isActive || isSelected ? .semibold : .regular))
                        .lineLimit(1)
                    if job.isFresh {
                        Text("새로하기")
                            .font(.caption2)
                            .foregroundStyle(palette.warn)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(palette.warnSoft, in: Capsule())
                    }
                }
                Text(job.folderURL.path)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            jobStatusBadge(job)
            if job.status == .queued && !model.isRunning {
                Button {
                    model.removeJob(id: job.id)
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("대기열에서 제거")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .contentShape(Rectangle())
        .onTapGesture {
            if !model.isRunning {
                model.selectJob(job)
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(isActive ? palette.accentSoft : (isSelected ? palette.surface2 : Color.clear))
        )
    }

    private func jobStatusBadge(_ job: SuperThumbnailJob) -> some View {
        HStack(spacing: 6) {
            switch job.status {
            case .queued:
                Text("대기 중")
                    .font(.caption2.bold())
                    .foregroundStyle(.secondary)
            case .running:
                ProgressView()
                    .controlSize(.mini)
                Text("\(job.completedCount)/\(job.totalCount)")
                    .font(.caption2.monospacedDigit().bold())
                    .foregroundStyle(palette.accent)
            case .paused:
                Text("일시정지")
                    .font(.caption2.bold())
                    .foregroundStyle(palette.warn)
            case .completed:
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                Text("완료")
                    .font(.caption2.bold())
                    .foregroundStyle(.green)
            case .cancelled:
                Text("중단됨")
                    .font(.caption2.bold())
                    .foregroundStyle(.secondary)
            case .failed:
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(palette.danger)
                Text("실패")
                    .font(.caption2.bold())
                    .foregroundStyle(palette.danger)
            }
        }
    }

    private var cleanupCard: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                Label("보관본 정리 중", systemImage: "trash.circle.fill")
                    .font(.title2.bold())
                    .foregroundStyle(palette.warn)
                Spacer()
                if model.cleanupPhase.isDeterminate {
                    Text(model.cleanupPhase.countText)
                        .font(.title3.monospacedDigit().bold())
                }
            }
            if model.cleanupPhase.isDeterminate {
                ProgressView(value: model.cleanupPhase.fractionCompleted)
                    .progressViewStyle(.linear)
                    .tint(palette.warn)
                    .scaleEffect(y: 1.6)
            } else {
                ProgressView()
                    .progressViewStyle(.linear)
                    .tint(palette.warn)
                    .scaleEffect(y: 1.6)
            }
            Text(model.cleanupPhase.activityText)
                .font(.body.weight(.medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(20)
        .background(cardBackground)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("기존 보관본 정리 진행")
        .accessibilityValue(model.cleanupPhase.accessibilityValueText)
    }

    private var discoveryCard: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 14) {
                MediaDiscoverySearchingIndicator()
                Text(MediaDiscoveryPhase.titleText)
                    .font(.title.bold())
                    .foregroundStyle(palette.accent)
                Spacer()
            }
            ProgressView()
                .progressViewStyle(.linear)
                .tint(palette.accent)
                .scaleEffect(y: 1.6)
            HStack(spacing: 12) {
                Text(model.discoveryPhase.activityText)
                    .font(.body.weight(.medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: model.discoveryPhase)
                Spacer(minLength: 8)
                Text(model.discoveryCounts.countText)
                    .font(.body.monospacedDigit().weight(.semibold))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .fixedSize()
                    .contentTransition(.numericText())
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: model.discoveryCounts)
            }
        }
        .padding(20)
        .background(cardBackground)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(model.discoveryPhase.accessibilityLabelText)
        .accessibilityValue(model.discoveryPhase.accessibilityValueText(with: model.discoveryCounts))
    }

    private var progressCard: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                Label("생성 진행", systemImage: "photo.stack.fill").font(.headline)
                Spacer()
                Text("\(model.completedCount.formatted()) / \(model.totalCount.formatted())")
                    .font(.title3.monospacedDigit().bold())
            }
            ProgressView(value: model.progress)
            Text(model.currentName)
                .font(.callout)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            HStack(spacing: 24) {
                metric("새로 생성", model.generatedCount)
                metric("기존", model.cachedCount)
                metric("실패", model.failedCount)
                Spacer()
                infoMetric("남은 예상시간", model.estimatedRemainingText)
                infoMetric("확인한 대상 용량", model.checkedDataText)
                infoMetric("썸네일 용량", model.thumbnailDataText)
            }
            if !model.status.isEmpty {
                Text(model.status).font(.callout).foregroundStyle(.secondary)
            }
        }
        .padding(20)
        .background(cardBackground)
    }

    private func previewCard(availableHeight: CGFloat) -> some View {
        let previewHeight = SuperThumbnailPreviewSizing.clamped(
            CGFloat(storedPreviewHeight),
            availableHeight: availableHeight
        )
        return VStack(alignment: .leading, spacing: 14) {
            Button {
                withAnimation(.easeInOut(duration: 0.2)) {
                    isPreviewExpanded.toggle()
                }
            } label: {
                HStack(spacing: 8) {
                    Label("미리보기", systemImage: "rectangle.stack.fill")
                        .font(.headline)
                        .foregroundStyle(.primary)
                    if !model.previewItems.isEmpty {
                        Text("(\(model.previewItems.count))")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Image(systemName: isPreviewExpanded ? "chevron.up" : "chevron.down")
                        .font(.subheadline.bold())
                        .foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("미리보기 영역")
            .accessibilityHint(isPreviewExpanded ? "미리보기를 접습니다." : "미리보기를 펼칩니다.")

            if isPreviewExpanded {
                if model.previewItems.isEmpty {
                    HStack(spacing: 8) {
                        Image(systemName: "photo.on.rectangle.angled")
                            .foregroundStyle(.tertiary)
                        Text(model.isRunning ? "썸네일을 생성하면 여기에 표시됩니다." : "생성된 수퍼썸네일이 여기에 표시됩니다.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 8)
                } else {
                    previewStrip(height: previewHeight)
                        .transition(.opacity.combined(with: .move(edge: .top)))
                    previewResizeHandle(height: previewHeight, availableHeight: availableHeight)
                }
            }
        }
        .padding(20)
        .background(cardBackground)
    }

    private func previewResizeHandle(height: CGFloat, availableHeight: CGFloat) -> some View {
        let isActive = dragStartHeight != nil || isHoveringResizeHandle || isResizeHandleFocused
        return HStack(spacing: 10) {
            Rectangle()
                .fill(palette.border2)
                .frame(height: 1)
            Capsule()
                .fill(isActive ? palette.accent : palette.muted)
                .frame(width: 48, height: 5)
            Text("드래그해 크기 조절")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize()
            Rectangle()
                .fill(palette.border2)
                .frame(height: 1)
        }
        .frame(maxWidth: .infinity)
        .frame(height: 22)
        .contentShape(Rectangle())
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(isActive ? palette.accentSoft : .clear)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .stroke(palette.accent.opacity(isResizeHandleFocused ? 0.8 : 0), lineWidth: 2)
        )
        .onHover { hovering in
            isHoveringResizeHandle = hovering
            if hovering {
                NSCursor.resizeUpDown.push()
            } else if dragStartHeight == nil {
                NSCursor.pop()
            }
        }
        .onDisappear {
            if isHoveringResizeHandle {
                isHoveringResizeHandle = false
                NSCursor.pop()
            }
        }
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { value in
                    let base = dragStartHeight ?? height
                    if dragStartHeight == nil {
                        dragStartHeight = base
                    }
                    setPreviewHeight(
                        SuperThumbnailPreviewSizing.resized(
                            from: base,
                            dragTranslation: value.translation.height,
                            availableHeight: availableHeight
                        )
                    )
                }
                .onEnded { _ in
                    dragStartHeight = nil
                    if !isHoveringResizeHandle {
                        NSCursor.pop()
                    }
                }
        )
        .simultaneousGesture(
            TapGesture(count: 2).onEnded {
                setPreviewHeight(SuperThumbnailPreviewSizing.defaultHeight, animated: true)
            }
        )
        .focusable()
        .focused($isResizeHandleFocused)
        .onKeyPress(.downArrow) {
            stepPreviewHeight(.increment, current: height, availableHeight: availableHeight)
            return .handled
        }
        .onKeyPress(.upArrow) {
            stepPreviewHeight(.decrement, current: height, availableHeight: availableHeight)
            return .handled
        }
        .help("위아래로 드래그해 미리보기 크기를 바꿉니다. 두 번 클릭하면 기본 크기로 돌아갑니다.")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("미리보기 크기 조절")
        .accessibilityValue(SuperThumbnailPreviewSizing.heightText(height))
        .accessibilityHint("값을 올리면 미리보기와 썸네일이 커지고, 내리면 작아집니다.")
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment:
                stepPreviewHeight(.increment, current: height, availableHeight: availableHeight)
            case .decrement:
                stepPreviewHeight(.decrement, current: height, availableHeight: availableHeight)
            @unknown default:
                break
            }
        }
    }

    private func stepPreviewHeight(
        _ direction: SuperThumbnailPreviewSizing.StepDirection,
        current: CGFloat,
        availableHeight: CGFloat
    ) {
        setPreviewHeight(
            SuperThumbnailPreviewSizing.stepped(current, direction, availableHeight: availableHeight),
            animated: true
        )
    }

    private func setPreviewHeight(_ height: CGFloat, animated: Bool = false) {
        let clamped = SuperThumbnailPreviewSizing.clamped(height)
        if animated, !reduceMotion {
            withAnimation(.easeOut(duration: 0.15)) {
                storedPreviewHeight = Double(clamped)
            }
        } else {
            storedPreviewHeight = Double(clamped)
        }
    }

    private func previewStrip(height: CGFloat) -> some View {
        let items = model.previewItems
        let cardSide = SuperThumbnailPreviewSizing.cardSide(forStripHeight: height)
        return ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: true) {
                LazyHStack(alignment: .bottom, spacing: -14) {
                    ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                        MacThumbnailCard(item: item, index: index, totalCount: items.count, baseSide: cardSide)
                            .id(item.id)
                            .transition(
                                .asymmetric(
                                    insertion: .move(edge: .leading).combined(with: .opacity),
                                    removal: .opacity
                                )
                            )
                    }
                }
                .padding(.leading, 14)
                .padding(.trailing, 28)
                .padding(.top, 16)
                .padding(.bottom, 10)
                .animation(
                    reduceMotion ? nil : .spring(response: 0.42, dampingFraction: 0.86),
                    value: items
                )
            }
            .frame(height: height)
            .background(
                LinearGradient(
                    colors: [palette.surface2, palette.surface],
                    startPoint: .top,
                    endPoint: .bottom
                ),
                in: RoundedRectangle(cornerRadius: 14, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .stroke(palette.border, lineWidth: 1)
            )
            .onChange(of: items.first?.id) { _, newest in
                guard let newest else { return }
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.3)) {
                    proxy.scrollTo(newest, anchor: .leading)
                }
            }
            .accessibilityLabel("생성된 수퍼썸네일 미리보기, 최신 항목이 왼쪽에 표시됩니다")
        }
    }

    private func metric(_ label: String, _ value: Int) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(value.formatted()).font(.title2.monospacedDigit().bold())
            Text(label).font(.caption).foregroundStyle(.secondary)
        }
    }

    private func infoMetric(_ label: String, _ value: String) -> some View {
        VStack(alignment: .trailing, spacing: 4) {
            Text(value).font(.callout.monospacedDigit().bold())
            Text(label).font(.caption).foregroundStyle(.secondary)
        }
    }

    private var footer: some View {
        VStack(spacing: 12) {
            Text("각 미디어 폴더의 .NasFinder-Vault에 iPhone과 호환되는 JPEG를 저장합니다. 중단하거나 앱을 닫아도 같은 폴더에서 이어갈 수 있습니다.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 12) {
                if model.isRunning {
                    Button(model.isPaused ? "계속" : "일시정지", action: model.togglePause)
                        .accessibilityLabel(model.isPaused ? "계속하기" : "일시정지")
                    Button("중단", role: .destructive, action: model.cancel)
                        .accessibilityLabel("작업 중단")
                }
                Spacer()
                if !model.isRunning {
                    Button("새로하기") {
                        isConfirmingFresh = true
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                    .disabled(model.selectedFolder == nil && !model.jobs.contains(where: { !$0.status.isTerminal }))
                    .accessibilityLabel("새로하기")
                    .accessibilityHint("선택한 폴더의 기존 .NasFinder-Vault를 삭제하고 처음부터 다시 만듭니다.")
                }
                Button(model.hasPendingResume ? "이어하기" : "수퍼썸네일 만들기", action: model.start)
                    .buttonStyle(ByungkiProminentButtonStyle(palette: palette))
                    .controlSize(.large)
                    .disabled((model.selectedFolder == nil && !model.jobs.contains(where: { !$0.status.isTerminal })) || model.isRunning)
                    .accessibilityLabel(model.hasPendingResume ? "이어하기" : "수퍼썸네일 만들기")
            }
        }
        .padding(.horizontal, 28)
        .padding(.vertical, 18)
        .background(palette.card)
    }
}

/// Continuously animated “searching” glyph for the discovery card.
struct MediaDiscoverySearchingIndicator: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isSweeping = false
    @ObservedObject private var theme = ByungkiThemeStore.shared

    private var palette: ByungkiPalette { theme.palette }

    var body: some View {
        Group {
            if reduceMotion {
                ProgressView()
                    .progressViewStyle(.circular)
                    .controlSize(.large)
            } else {
                ZStack {
                    Circle()
                        .stroke(palette.accent.opacity(0.25), lineWidth: 3)
                    Circle()
                        .trim(from: 0, to: 0.3)
                        .stroke(palette.accent, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                        .rotationEffect(.degrees(isSweeping ? 360 : 0))
                        .animation(.linear(duration: 1.2).repeatForever(autoreverses: false), value: isSweeping)
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(palette.accent)
                }
                .onAppear { isSweeping = true }
                .onDisappear { isSweeping = false }
            }
        }
        .frame(width: 40, height: 40)
        .accessibilityHidden(true)
    }
}

struct MacThumbnailCard: View {
    let item: SuperThumbnailMacPreviewItem
    var index = 0
    var totalCount = 1
    var baseSide: CGFloat = 112
    @ObservedObject private var theme = ByungkiThemeStore.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var isNewest: Bool { index == 0 }
    private var depth: CGFloat { CGFloat(min(index, 4)) }
    private var side: CGFloat { baseSide * max(0.72, 1 - depth * 0.07) }
    private var labelWidth: CGFloat { max(side, 72) }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ZStack(alignment: .bottomTrailing) {
                MacThumbnailImage(
                    fileURL: item.vaultFileURL,
                    maxPixelSize: SuperThumbnailPreviewSizing.maxPixelSize(forCardSide: baseSide)
                )
                .frame(width: side, height: side)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .stroke(
                            isNewest ? theme.palette.accent.opacity(0.7) : theme.palette.border2,
                            lineWidth: isNewest ? 1.5 : 1
                        )
                )

                if item.isFolder {
                    Image(systemName: "folder.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(theme.palette.onAccent)
                        .padding(3)
                        .background(theme.palette.accent, in: RoundedRectangle(cornerRadius: 4))
                        .padding(4)
                        .accessibilityLabel("폴더")
                }
            }
            .rotation3DEffect(
                .degrees(reduceMotion || isNewest ? 0 : -Double(depth) * 3.2),
                axis: (x: 0, y: 1, z: 0),
                anchor: .leading
            )
            .shadow(
                color: .black.opacity(isNewest ? 0.22 : 0.12),
                radius: isNewest ? 8 : 4,
                y: 2
            )
            .frame(width: labelWidth, height: baseSide, alignment: .bottomLeading)

            Text(item.name)
                .font(isNewest ? .caption.weight(.medium) : .caption2)
                .foregroundStyle(isNewest ? .primary : .secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(width: labelWidth, alignment: .leading)
        }
        .zIndex(Double(totalCount - index))
        .accessibilityElement(children: .combine)
        .accessibilityLabel(item.isFolder ? "폴더 \(item.name)" : item.name)
        .accessibilityValue(isNewest ? "가장 최근 생성" : "")
    }
}

struct MacThumbnailImage: View {
    let fileURL: URL
    var maxPixelSize = 160
    @State private var image: NSImage?

    var body: some View {
        Group {
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else {
                Color.secondary.opacity(0.08)
                    .overlay(
                        Image(systemName: "photo")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    )
            }
        }
        .task(id: "\(fileURL.path)#\(maxPixelSize)") {
            let maxPixelSize = maxPixelSize
            let fileURL = fileURL
            let decoded: NSImage? = await Task.detached(priority: .utility) {
                guard let source = CGImageSourceCreateWithURL(fileURL as CFURL, nil) else { return nil }
                let options: [CFString: Any] = [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
                ]
                guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
                    return nil
                }
                return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
            }.value
            if decoded != nil || image == nil {
                image = decoded
            }
        }
    }
}
