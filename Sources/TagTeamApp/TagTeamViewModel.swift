import AppKit
import CoreGraphics
import Foundation
import ImageIO
import Observation
import SwiftUI
import TagTeamCore

enum PhotoFilterMode: Equatable, Hashable {
    case all
    case matched
    case filteredOut
    case undetected
    case jersey(String)

    var label: String {
        switch self {
        case .all: return "All"
        case .matched: return "Matched"
        case .filteredOut: return "Filtered"
        case .undetected: return "Undetected"
        case .jersey(let num): return "#\(num)"
        }
    }
}

private struct PersistedTagTeamPreferences: Codable {
    var folderPrefix: String
    var rosterText: String
    var multiPlayerPolicy: MultiPlayerPolicy
    var fileTransferMode: FileTransferMode
    var metadataPolicy: MetadataTagPolicy
    var minConfidence: Double
    var minPlayerHeightFraction: Double
    var minSharpness: Double?
    var teamColorFilterEnabled: Bool?
    var teamColors: [JerseyColor]?
    var primaryTeamColor: JerseyColor?
    var liberoColorEnabled: Bool?
    var liberoTeamColor: JerseyColor?
    var jerseyColorTolerance: Double?
    var enableEnhancedSecondPass: Bool
    var fastDecodeEnabled: Bool?
    var burstSyncEnabled: Bool?
    var burstWindowSeconds: Double?
    var saveLogInPhotoFolder: Bool?
    var includeAllImageFormats: Bool
    var conflictPolicy: FileConflictPolicy?
    var skipExisting: Bool?
    var showBoundingBoxes: Bool
    var showTorsoBoxes: Bool
}

@MainActor
@Observable
final class TagTeamViewModel {
    private static let prefsKey = "TagTeam.Preferences.v1"
    private var isRestoringPreferences = false
    @ObservationIgnored private var keyMonitor: Any?

    // Source Folder & Discovered Files
    var inputFolder: URL?
    var imageURLs: [URL] = []
    var resultsByURL: [URL: PhotoAnalysisResult] = [:]
    var syncedResultsByURL: [URL: PhotoAnalysisResult] = [:]
    var suppressedNumbersByURL: [URL: Set<String>] = [:]
    var selectedPhotoURL: URL?
    var filterMode: PhotoFilterMode = .all
    var isDropTargeted: Bool = false

    // Preview & Thumbnails
    var previewImage: NSImage?
    var thumbnails: [URL: NSImage] = [:]
    var showBoundingBoxes: Bool = true {
        didSet { savePreferences() }
    }
    var showTorsoBoxes: Bool = false {
        didSet { savePreferences() }
    }
    var manualJerseyInput: String = ""

    // Detection & Sorting Configuration
    var rosterText: String = "" {
        didSet { savePreferences() }
    }
    var folderPrefix: String = "jersey_" {
        didSet { savePreferences() }
    }
    var multiPlayerPolicy: MultiPlayerPolicy = .allDetectedPlayers {
        didSet { savePreferences() }
    }
    var fileTransferMode: FileTransferMode = .copyClone {
        didSet { savePreferences() }
    }
    var metadataPolicy: MetadataTagPolicy = .embedLosslessIPTCAndEXIF {
        didSet { savePreferences() }
    }
    var minConfidence: Double = 0.42 {
        didSet { savePreferences() }
    }
    var minPlayerHeightFraction: Double = 0.09 {
        didSet { savePreferences() }
    }
    var minSharpness: Double = 0.0 {
        didSet { savePreferences() }
    }
    var teamColorFilterEnabled: Bool = false {
        didSet { savePreferences() }
    }
    var teamColors: [JerseyColor] = [JerseyColor(red: 132, green: 188, blue: 220)] {
        didSet { savePreferences() }
    }
    var jerseyColorTolerance: Double = 28.0 {
        didSet { savePreferences() }
    }
    var enableEnhancedSecondPass: Bool = true {
        didSet { savePreferences() }
    }
    var fastDecodeEnabled: Bool = true {
        didSet { savePreferences() }
    }
    var burstSyncEnabled: Bool = true {
        didSet {
            savePreferences()
            if !isRestoringPreferences {
                recomputeBurstSync()
            }
        }
    }
    var burstWindowSeconds: Double = 1.8 {
        didSet {
            savePreferences()
            if !isRestoringPreferences {
                recomputeBurstSync()
            }
        }
    }
    var saveLogInPhotoFolder: Bool = false {
        didSet { savePreferences() }
    }
    var includeAllImageFormats: Bool = false {
        didSet {
            savePreferences()
            if !isRestoringPreferences, let folder = inputFolder {
                loadFolder(folder, autoAnalyze: false)
            }
        }
    }
    var conflictPolicy: FileConflictPolicy = .skipExisting {
        didSet { savePreferences() }
    }

    // Progress & Status
    var isAnalyzing: Bool = false
    var analyzeCompleted: Int = 0
    var analyzeTotal: Int = 0
    var currentFileName: String = ""
    var hasAnalyzedCurrentFolder: Bool = false

    var isSorting: Bool = false
    var sortCompleted: Int = 0
    var sortTotal: Int = 0
    var lastSortSummary: SortBatchSummary?
    var lastLogURL: URL?
    var lastScanDurationSeconds: Double = 0
    var errorMessage: String?

    private let sorter = BatchSorter()
    private var analyzeTask: Task<Void, Never>?
    private var sortTask: Task<Void, Never>?
    private var previewTask: Task<Void, Never>?
    private var thumbnailTask: Task<Void, Never>?

    init() {
        restorePreferences()
        installKeyboardMonitor()
    }

    // MARK: - Persistence

    private func restorePreferences() {
        guard let data = UserDefaults.standard.data(forKey: Self.prefsKey),
              let prefs = try? JSONDecoder().decode(PersistedTagTeamPreferences.self, from: data) else {
            return
        }
        isRestoringPreferences = true
        defer { isRestoringPreferences = false }

        folderPrefix = prefs.folderPrefix
        rosterText = prefs.rosterText
        multiPlayerPolicy = prefs.multiPlayerPolicy
        fileTransferMode = prefs.fileTransferMode
        metadataPolicy = prefs.metadataPolicy
        minConfidence = prefs.minConfidence
        minPlayerHeightFraction = prefs.minPlayerHeightFraction
        if let savedSharp = prefs.minSharpness {
            minSharpness = savedSharp
        }
        if let savedColorEnabled = prefs.teamColorFilterEnabled {
            teamColorFilterEnabled = savedColorEnabled
        }
        if let savedList = prefs.teamColors, !savedList.isEmpty {
            teamColors = savedList
        } else {
            var migrated: [JerseyColor] = []
            if let savedPrimaryColor = prefs.primaryTeamColor {
                migrated.append(savedPrimaryColor)
            }
            if prefs.liberoColorEnabled == true, let savedLiberoColor = prefs.liberoTeamColor {
                migrated.append(savedLiberoColor)
            }
            if !migrated.isEmpty {
                teamColors = migrated
            }
        }
        if let savedTolerance = prefs.jerseyColorTolerance {
            jerseyColorTolerance = savedTolerance
        }
        enableEnhancedSecondPass = prefs.enableEnhancedSecondPass
        if let savedFast = prefs.fastDecodeEnabled {
            fastDecodeEnabled = savedFast
        }
        if let savedBurstSync = prefs.burstSyncEnabled {
            burstSyncEnabled = savedBurstSync
        }
        if let savedBurstWindow = prefs.burstWindowSeconds {
            burstWindowSeconds = savedBurstWindow
        }
        if let savedLocalLog = prefs.saveLogInPhotoFolder {
            saveLogInPhotoFolder = savedLocalLog
        }
        includeAllImageFormats = prefs.includeAllImageFormats
        if let savedConflict = prefs.conflictPolicy {
            conflictPolicy = savedConflict
        } else {
            conflictPolicy = .skipExisting
        }
        showBoundingBoxes = prefs.showBoundingBoxes
        showTorsoBoxes = prefs.showTorsoBoxes
    }

    private func savePreferences() {
        guard !isRestoringPreferences else { return }
        let prefs = PersistedTagTeamPreferences(
            folderPrefix: folderPrefix,
            rosterText: rosterText,
            multiPlayerPolicy: multiPlayerPolicy,
            fileTransferMode: fileTransferMode,
            metadataPolicy: metadataPolicy,
            minConfidence: minConfidence,
            minPlayerHeightFraction: minPlayerHeightFraction,
            minSharpness: minSharpness,
            teamColorFilterEnabled: teamColorFilterEnabled,
            teamColors: teamColors,
            primaryTeamColor: teamColors.first,
            liberoColorEnabled: teamColors.count > 1,
            liberoTeamColor: teamColors.dropFirst().first,
            jerseyColorTolerance: jerseyColorTolerance,
            enableEnhancedSecondPass: enableEnhancedSecondPass,
            fastDecodeEnabled: fastDecodeEnabled,
            burstSyncEnabled: burstSyncEnabled,
            burstWindowSeconds: burstWindowSeconds,
            saveLogInPhotoFolder: saveLogInPhotoFolder,
            includeAllImageFormats: includeAllImageFormats,
            conflictPolicy: conflictPolicy,
            skipExisting: conflictPolicy == .skipExisting,
            showBoundingBoxes: showBoundingBoxes,
            showTorsoBoxes: showTorsoBoxes
        )
        if let data = try? JSONEncoder().encode(prefs) {
            UserDefaults.standard.set(data, forKey: Self.prefsKey)
        }
    }

    // MARK: - Derived Properties

    var activeTeamColors: [JerseyColor] {
        guard teamColorFilterEnabled else { return [] }
        return teamColors
    }

    /// Config used during Vision scanning: leaves roster, team colors, burst sync, and multi-player policy
    /// unfiltered so toggling/adjusting them in the UI updates all photos instantaneously with zero re-scanning!
    var analysisConfig: TagTeamConfig {
        TagTeamConfig(
            folderPrefix: folderPrefix,
            minConfidence: minConfidence,
            minPlayerHeightFraction: minPlayerHeightFraction,
            minSharpness: minSharpness,
            rosterFilter: [],
            teamJerseyColors: [],
            jerseyColorTolerance: jerseyColorTolerance,
            multiPlayerPolicy: .allDetectedPlayers,
            fileTransferMode: fileTransferMode,
            metadataPolicy: metadataPolicy,
            includeAllImageFormats: includeAllImageFormats,
            conflictPolicy: conflictPolicy,
            enableEnhancedSecondPass: enableEnhancedSecondPass,
            fastDecodeEnabled: fastDecodeEnabled,
            burstSyncEnabled: false,
            burstWindowSeconds: burstWindowSeconds
        )
    }

    var currentConfig: TagTeamConfig {
        TagTeamConfig(
            folderPrefix: folderPrefix,
            minConfidence: minConfidence,
            minPlayerHeightFraction: minPlayerHeightFraction,
            minSharpness: minSharpness,
            rosterFilter: JerseyNumberParser.parseRoster(rosterText),
            teamJerseyColors: activeTeamColors,
            jerseyColorTolerance: jerseyColorTolerance,
            multiPlayerPolicy: multiPlayerPolicy,
            fileTransferMode: fileTransferMode,
            metadataPolicy: metadataPolicy,
            includeAllImageFormats: includeAllImageFormats,
            conflictPolicy: conflictPolicy,
            enableEnhancedSecondPass: enableEnhancedSecondPass,
            fastDecodeEnabled: fastDecodeEnabled,
            burstSyncEnabled: burstSyncEnabled,
            burstWindowSeconds: burstWindowSeconds
        )
    }

    private func recomputeBurstSync() {
        guard !resultsByURL.isEmpty else {
            syncedResultsByURL = [:]
            return
        }
        guard burstSyncEnabled && resultsByURL.count >= 2 else {
            syncedResultsByURL = resultsByURL
            return
        }
        let ordered = imageURLs.compactMap { resultsByURL[$0] }
        let synced = BurstSyncEngine.synchronize(
            results: ordered,
            burstWindowSeconds: burstWindowSeconds
        )
        var map: [URL: PhotoAnalysisResult] = [:]
        map.reserveCapacity(synced.count)
        for res in synced {
            map[res.sourceURL] = res
        }
        syncedResultsByURL = map
    }

    private func baseResult(for url: URL) -> PhotoAnalysisResult? {
        syncedResultsByURL[url] ?? resultsByURL[url]
    }

    func hasRawDetections(for url: URL) -> Bool {
        baseResult(for: url)?.hasDetections == true
    }

    var burstSyncedDetectionCount: Int {
        guard burstSyncEnabled else { return 0 }
        return orderedResults.reduce(0) { acc, res in
            acc + res.detections.filter { $0.source == .burstPropagated }.count
        }
    }

    /// Applies live Team/Libero Jersey Color filter, Team Roster filter, and Primary-Only policy
    /// instantaneously on top of the cached (and optionally burst-synced) Vision scan results.
    func effectiveResult(for url: URL) -> PhotoAnalysisResult? {
        guard let raw = baseResult(for: url) else { return nil }
        let roster = JerseyNumberParser.parseRoster(rosterText)
        let colors = activeTeamColors
        let tol = jerseyColorTolerance
        let suppressed = suppressedNumbersByURL[url] ?? []

        var filtered = raw.detections.filter { det in
            if det.source == .manual { return true }
            if suppressed.contains(det.number) { return false }
            if !roster.isEmpty && !roster.contains(det.number) {
                return false
            }
            if !colors.isEmpty, let jc = det.jerseyColor {
                if !jc.matches(anyOf: colors, tolerance: tol) {
                    return false
                }
            }
            return true
        }

        // Re-rank primary subject among remaining detections
        for idx in filtered.indices {
            filtered[idx].isPrimarySubject = false
        }
        if !filtered.isEmpty {
            let bestIdx = filtered.indices.max { lhsIdx, rhsIdx in
                let a = filtered[lhsIdx]
                let b = filtered[rhsIdx]
                let aScore = a.sharpnessScore * 0.55 + min(1.0, sqrt(a.personBox?.area ?? 0.01) * 2.2) * 0.30 + a.confidence * 0.15
                let bScore = b.sharpnessScore * 0.55 + min(1.0, sqrt(b.personBox?.area ?? 0.01) * 2.2) * 0.30 + b.confidence * 0.15
                return aScore < bScore
            }
            if let bestIdx {
                filtered[bestIdx].isPrimarySubject = true
            }
        }

        if multiPlayerPolicy == .primarySubjectOnly {
            let manuals = filtered.filter { $0.source == .manual }
            if let primary = filtered.first(where: \.isPrimarySubject) {
                var kept = [primary]
                for m in manuals where m.id != primary.id {
                    kept.append(m)
                }
                filtered = kept
            }
        }

        filtered.sort { lhs, rhs in
            if lhs.isPrimarySubject != rhs.isPrimarySubject {
                return lhs.isPrimarySubject
            }
            return JerseyNumberParser.compareNumbers(lhs.number, rhs.number)
        }

        return PhotoAnalysisResult(
            sourceURL: raw.sourceURL,
            imageWidth: raw.imageWidth,
            imageHeight: raw.imageHeight,
            captureDate: raw.captureDate,
            detectedPlayerCount: raw.detectedPlayerCount,
            detections: filtered,
            unidentifiedPlayers: raw.unidentifiedPlayers,
            durationSeconds: raw.durationSeconds,
            errorDescription: raw.errorDescription
        )
    }

    var parsedRosterCount: Int {
        JerseyNumberParser.parseRoster(rosterText).count
    }

    var orderedResults: [PhotoAnalysisResult] {
        imageURLs.compactMap { effectiveResult(for: $0) }
    }

    var matchedPhotoCount: Int {
        orderedResults.filter(\.hasDetections).count
    }

    /// Photos where Vision (or Burst Sync) detected >= 1 jersey number, but ALL detections were filtered out by Team Color / Roster.
    var filteredOutPhotoCount: Int {
        imageURLs.filter { url in
            guard let raw = baseResult(for: url), raw.hasDetections else { return false }
            return effectiveResult(for: url)?.hasDetections == false
        }.count
    }

    /// Photos where Vision + Burst Sync truly detected 0 jersey numbers.
    var undetectedPhotoCount: Int {
        imageURLs.filter { url in
            guard let raw = baseResult(for: url) else { return false }
            return !raw.hasDetections
        }.count
    }

    /// Detections on `url` that were read by Vision/Burst Sync but hidden by the active Team Color / Roster filter.
    func filteredOutDetections(for url: URL) -> [JerseyDetection] {
        guard let raw = baseResult(for: url) else { return [] }
        let suppressed = suppressedNumbersByURL[url] ?? []
        let keptIDs = Set(effectiveResult(for: url)?.detections.map(\.id) ?? [])
        return raw.detections.filter { !keptIDs.contains($0.id) && !suppressed.contains($0.number) }
    }

    /// Unique detected jersey numbers with their photo counts, sorted naturally (`0, 00, 1, 2, ..., 12`).
    var jerseySummaryCounts: [(number: String, count: Int)] {
        var counts: [String: Int] = [:]
        for result in orderedResults {
            for num in result.uniqueNumbers {
                counts[num, default: 0] += 1
            }
        }
        return counts.keys
            .sorted(by: JerseyNumberParser.compareNumbers)
            .map { ($0, counts[$0] ?? 0) }
    }

    var filteredURLs: [URL] {
        switch filterMode {
        case .all:
            return imageURLs
        case .matched:
            return imageURLs.filter { effectiveResult(for: $0)?.hasDetections == true }
        case .filteredOut:
            return imageURLs.filter { url in
                guard let raw = baseResult(for: url), raw.hasDetections else { return false }
                return effectiveResult(for: url)?.hasDetections == false
            }
        case .undetected:
            return imageURLs.filter { url in
                guard let raw = baseResult(for: url) else { return false }
                return !raw.hasDetections
            }
        case .jersey(let num):
            return imageURLs.filter { effectiveResult(for: $0)?.uniqueNumbers.contains(num) == true }
        }
    }

    var selectedResult: PhotoAnalysisResult? {
        guard let url = selectedPhotoURL else { return nil }
        return effectiveResult(for: url)
    }

    func setOnlyTeamColor(_ color: JerseyColor) {
        teamColors = [color]
        teamColorFilterEnabled = true
    }

    func addTeamColor(_ color: JerseyColor) {
        if !teamColorFilterEnabled {
            teamColors = [color]
            teamColorFilterEnabled = true
            return
        }
        if !teamColors.contains(where: { $0.gymDistance(to: color) <= 4.0 }) {
            teamColors.append(color)
        }
    }

    func addBlankTeamColor() {
        let presets: [JerseyColor] = [
            JerseyColor(red: 132, green: 188, blue: 220), // Light blue
            JerseyColor(red: 245, green: 245, blue: 245), // White (Libero)
            JerseyColor(red: 18, green: 30, blue: 62),    // Dark Navy
            JerseyColor(red: 24, green: 24, blue: 28),    // Black
            JerseyColor(red: 195, green: 42, blue: 48),   // Red
            JerseyColor(red: 140, green: 145, blue: 155)  // Heather Gray
        ]
        let nextColor = presets.first { candidate in
            !teamColors.contains(where: { $0.gymDistance(to: candidate) <= 12.0 })
        } ?? JerseyColor(red: 180, green: 180, blue: 185)
        teamColors.append(nextColor)
        teamColorFilterEnabled = true
    }

    func removeTeamColor(at index: Int) {
        guard teamColors.indices.contains(index) else { return }
        if teamColors.count > 1 {
            teamColors.remove(at: index)
        } else {
            teamColorFilterEnabled = false
        }
    }

    func bindingForTeamColor(at index: Int) -> Binding<Color> {
        Binding(
            get: { [weak self] in
                guard let self, self.teamColors.indices.contains(index) else {
                    return .blue
                }
                return self.swiftUIColor(from: self.teamColors[index])
            },
            set: { [weak self] newColor in
                guard let self, self.teamColors.indices.contains(index) else { return }
                self.teamColors[index] = self.jerseyColor(from: newColor)
            }
        )
    }

    var colorToleranceLabel: String {
        if jerseyColorTolerance <= 21 { return "Strict (\(Int(round(jerseyColorTolerance))))" }
        if jerseyColorTolerance <= 33 { return "Balanced (\(Int(round(jerseyColorTolerance))))" }
        return "Wide (\(Int(round(jerseyColorTolerance))))"
    }

    private func swiftUIColor(from jc: JerseyColor) -> Color {
        Color(
            red: Double(jc.red) / 255.0,
            green: Double(jc.green) / 255.0,
            blue: Double(jc.blue) / 255.0
        )
    }

    private func jerseyColor(from color: Color) -> JerseyColor {
        let ns = NSColor(color).usingColorSpace(.sRGB) ?? NSColor.systemBlue
        return JerseyColor(
            red: UInt8(min(max(Int((ns.redComponent * 255.0).rounded()), 0), 255)),
            green: UInt8(min(max(Int((ns.greenComponent * 255.0).rounded()), 0), 255)),
            blue: UInt8(min(max(Int((ns.blueComponent * 255.0).rounded()), 0), 255))
        )
    }

    // MARK: - Keyboard Arrow Navigation

    func resignTextFieldFocus() {
        NSApp.keyWindow?.makeFirstResponder(nil)
    }

    private func installKeyboardMonitor() {
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            let isEditingText = (NSApp.keyWindow?.firstResponder is NSTextView)
            if isEditingText {
                if event.keyCode == 53 { // Escape
                    self.resignTextFieldFocus()
                    return nil
                }
                return event
            }

            let disallowed = event.modifierFlags.intersection([.command, .option, .control, .shift])
            guard disallowed.isEmpty else { return event }

            switch event.keyCode {
            case 123: // Left Arrow
                self.selectPreviousPhoto()
                return nil
            case 124: // Right Arrow
                self.selectNextPhoto()
                return nil
            default:
                return event
            }
        }
    }

    func selectPreviousPhoto() {
        let list = filteredURLs
        guard !list.isEmpty else { return }
        guard let current = selectedPhotoURL, let idx = list.firstIndex(of: current) else {
            selectPhoto(list[0])
            return
        }
        if idx > 0 {
            selectPhoto(list[idx - 1])
        }
    }

    func selectNextPhoto() {
        let list = filteredURLs
        guard !list.isEmpty else { return }
        guard let current = selectedPhotoURL, let idx = list.firstIndex(of: current) else {
            selectPhoto(list[0])
            return
        }
        if idx + 1 < list.count {
            selectPhoto(list[idx + 1])
        }
    }

    // MARK: - Folder Loading

    func openFolderPicker() {
        let panel = NSOpenPanel()
        panel.title = "Choose Sports Photo Folder"
        panel.message = "Select a folder of sports JPEGs to scan for jersey numbers."
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = false

        if panel.runModal() == .OK, let url = panel.url {
            loadFolder(url, autoAnalyze: true)
        }
    }

    func handleDroppedURLs(_ urls: [URL]) {
        guard let first = urls.first else { return }
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: first.path, isDirectory: &isDir) {
            let folderURL = isDir.boolValue ? first : first.deletingLastPathComponent()
            loadFolder(folderURL, autoAnalyze: true)
            if !isDir.boolValue {
                selectPhoto(first)
            }
        }
    }

    func loadFolder(_ folderURL: URL, autoAnalyze: Bool = false) {
        analyzeTask?.cancel()
        sortTask?.cancel()
        isAnalyzing = false
        isSorting = false
        errorMessage = nil
        lastSortSummary = nil
        hasAnalyzedCurrentFolder = false
        inputFolder = folderURL
        resultsByURL.removeAll()
        syncedResultsByURL.removeAll()
        suppressedNumbersByURL.removeAll()
        thumbnails.removeAll()
        filterMode = .all

        do {
            let urls = try sorter.discoverImages(
                in: folderURL,
                includeAllImageFormats: includeAllImageFormats
            )
            imageURLs = urls
            selectedPhotoURL = urls.first
            if urls.isEmpty {
                previewImage = nil
                errorMessage = "No matching JPEG files found in \"\(folderURL.lastPathComponent)\"."
            } else {
                loadPreview(for: urls[0])
                loadThumbnails(for: urls)
                Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .milliseconds(50))
                    self?.resignTextFieldFocus()
                }
                if autoAnalyze {
                    startAnalysis()
                }
            }
        } catch {
            imageURLs = []
            selectedPhotoURL = nil
            previewImage = nil
            errorMessage = error.localizedDescription
        }
    }

    func selectPhoto(_ url: URL) {
        guard selectedPhotoURL != url else { return }
        selectedPhotoURL = url
        loadPreview(for: url)
    }

    func setFilter(_ mode: PhotoFilterMode) {
        filterMode = mode
        let list = filteredURLs
        if let current = selectedPhotoURL, list.contains(current) {
            return
        }
        if let first = list.first {
            selectPhoto(first)
        } else {
            selectedPhotoURL = nil
            previewImage = nil
        }
    }

    // MARK: - Analysis (Vision Local Scan)

    func startAnalysis() {
        guard let inputFolder, !imageURLs.isEmpty, !isAnalyzing, !isSorting else { return }

        analyzeTask?.cancel()
        errorMessage = nil
        lastSortSummary = nil
        resultsByURL.removeAll()
        syncedResultsByURL.removeAll()
        suppressedNumbersByURL.removeAll()
        hasAnalyzedCurrentFolder = false
        isAnalyzing = true
        analyzeCompleted = 0
        analyzeTotal = imageURLs.count
        currentFileName = ""

        let config = analysisConfig
        let files = imageURLs
        let batchSorter = sorter
        let scanStart = CFAbsoluteTimeGetCurrent()

        analyzeTask = Task { @MainActor [weak self] in
            guard let vm = self else { return }
            do {
                let results = try await batchSorter.analyzeFolder(
                    at: inputFolder,
                    config: config,
                    onlyFiles: files
                ) { [weak vm] progress in
                    Task { @MainActor in
                        vm?.analyzeCompleted = progress.completed
                        vm?.analyzeTotal = progress.total
                        vm?.currentFileName = progress.currentFileName
                        vm?.resultsByURL[progress.latestResult.sourceURL] = progress.latestResult
                    }
                }
                for res in results {
                    vm.resultsByURL[res.sourceURL] = res
                }
                vm.recomputeBurstSync()
                vm.isAnalyzing = false
                vm.hasAnalyzedCurrentFolder = true
                vm.lastScanDurationSeconds = CFAbsoluteTimeGetCurrent() - scanStart
                vm.writeCurrentScanLog()
            } catch is CancellationError {
                vm.isAnalyzing = false
            } catch {
                vm.isAnalyzing = false
                vm.errorMessage = error.localizedDescription
            }
        }
    }

    func cancelAnalysis() {
        analyzeTask?.cancel()
        isAnalyzing = false
    }

    // MARK: - Manual Tag Editing (Review & Fix before Sorting)

    func addManualJerseyNumber() {
        guard let url = selectedPhotoURL else { return }
        let parsed = JerseyNumberParser.parseRoster(manualJerseyInput)
        guard !parsed.isEmpty else { return }

        var result = resultsByURL[url] ?? PhotoAnalysisResult(
            sourceURL: url,
            imageWidth: Int(previewImage?.size.width ?? 0),
            imageHeight: Int(previewImage?.size.height ?? 0),
            detectedPlayerCount: 0,
            detections: [],
            durationSeconds: 0
        )

        for num in parsed.sorted(by: JerseyNumberParser.compareNumbers) {
            suppressedNumbersByURL[url]?.remove(num)
            if !result.uniqueNumbers.contains(num) {
                result.detections.append(JerseyDetection(
                    number: num,
                    confidence: 1.0,
                    isPrimarySubject: result.detections.isEmpty,
                    source: .manual
                ))
            }
        }

        resultsByURL[url] = result
        recomputeBurstSync()
        manualJerseyInput = ""
        resignTextFieldFocus()
    }

    func removeJerseyNumber(_ number: String, from url: URL) {
        suppressedNumbersByURL[url, default: []].insert(number)
        if var result = resultsByURL[url] {
            result.detections.removeAll { $0.number == number }
            resultsByURL[url] = result
        }
        recomputeBurstSync()
    }

    // MARK: - Sort & Tag Execution

    func startSortAndTag() {
        guard let inputFolder, !orderedResults.isEmpty, !isAnalyzing, !isSorting else { return }

        let resultsToSort = orderedResults
        let filteredURLsSet = Set(imageURLs.filter { url in
            guard let raw = baseResult(for: url), raw.hasDetections else { return false }
            return effectiveResult(for: url)?.hasDetections == false
        })
        let config = currentConfig
        let batchSorter = sorter

        errorMessage = nil
        lastSortSummary = nil
        isSorting = true
        sortCompleted = 0
        sortTotal = resultsToSort.count
        currentFileName = ""

        sortTask = Task { @MainActor [weak self] in
            guard let vm = self else { return }
            do {
                let summary = try await batchSorter.sortAndTag(
                    results: resultsToSort,
                    in: inputFolder,
                    config: config,
                    filteredOutURLs: filteredURLsSet
                ) { [weak vm] progress in
                    Task { @MainActor in
                        vm?.sortCompleted = progress.completed
                        vm?.sortTotal = progress.total
                        vm?.currentFileName = progress.currentFileName
                    }
                }
                vm.isSorting = false
                vm.lastSortSummary = summary
                vm.writeCurrentScanLog(appendingSortSummary: summary)
            } catch is CancellationError {
                vm.isSorting = false
            } catch {
                vm.isSorting = false
                vm.errorMessage = error.localizedDescription
            }
        }
    }

    func cancelSort() {
        sortTask?.cancel()
        isSorting = false
    }

    func revealOutputInFinder() {
        if let folders = lastSortSummary?.createdFolders.filter({ FileManager.default.fileExists(atPath: $0.path) }),
           !folders.isEmpty {
            NSWorkspace.shared.activateFileViewerSelecting(folders)
        } else if let inputFolder {
            NSWorkspace.shared.activateFileViewerSelecting([inputFolder])
        }
    }

    func revealPhotoInFinder(_ url: URL) {
        if FileManager.default.fileExists(atPath: url.path) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
    }

    // MARK: - Scan & Sort Log File

    func writeCurrentScanLog(appendingSortSummary sortSummary: SortBatchSummary? = nil) {
        guard let inputFolder, !imageURLs.isEmpty else { return }
        let rawList = imageURLs.compactMap { baseResult(for: $0) }
        guard !rawList.isEmpty else { return }
        let effectiveList = imageURLs.compactMap { effectiveResult(for: $0) }
        let cfg = currentConfig

        var content = RunLogger.formatScanReport(
            inputFolder: inputFolder,
            rawResults: rawList,
            effectiveResults: effectiveList,
            config: cfg,
            totalDurationSeconds: lastScanDurationSeconds
        )
        if let sortSummary {
            content += RunLogger.formatSortSection(summary: sortSummary, config: cfg)
        }

        do {
            let localCopyFolder = saveLogInPhotoFolder ? inputFolder : nil
            let savedURL = try RunLogger.saveLog(content: content, alsoSaveInFolder: localCopyFolder)
            lastLogURL = savedURL
        } catch {
            // Non-fatal; never interrupt photo sorting if log write fails
        }
    }

    func openLatestLog() {
        // Refresh log first so any live Team Color / Roster / Manual edits are reflected in latest.log!
        if hasAnalyzedCurrentFolder {
            writeCurrentScanLog(appendingSortSummary: lastSortSummary)
        }
        let target = lastLogURL ?? RunLogger.latestLogURL
        if FileManager.default.fileExists(atPath: target.path) {
            NSWorkspace.shared.open(target)
        }
    }

    func revealLogsFolderInFinder() {
        if hasAnalyzedCurrentFolder {
            writeCurrentScanLog(appendingSortSummary: lastSortSummary)
        }
        let target = lastLogURL ?? RunLogger.latestLogURL
        if FileManager.default.fileExists(atPath: target.path) {
            NSWorkspace.shared.activateFileViewerSelecting([target])
        } else {
            NSWorkspace.shared.activateFileViewerSelecting([RunLogger.logsDirectoryURL])
        }
    }

    // MARK: - Preview & Thumbnail Loading

    private func loadPreview(for url: URL) {
        previewTask?.cancel()
        previewTask = Task { [weak self] in
            let cgPreview: CGImage? = await Task.detached(priority: .userInitiated) {
                guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
                let opts: [CFString: Any] = [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceThumbnailMaxPixelSize: 1800,
                    kCGImageSourceCreateThumbnailWithTransform: true
                ]
                return CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
            }.value

            guard !Task.isCancelled else { return }
            if let cgPreview {
                let nsImg = NSImage(cgImage: cgPreview, size: NSSize(width: cgPreview.width, height: cgPreview.height))
                await MainActor.run {
                    self?.previewImage = nsImg
                }
            }
        }
    }

    private func loadThumbnails(for urls: [URL]) {
        thumbnailTask?.cancel()
        thumbnailTask = Task { [weak self] in
            for url in urls.prefix(300) {
                if Task.isCancelled { break }
                let cgThumb: CGImage? = await Task.detached(priority: .utility) {
                    guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
                    let opts: [CFString: Any] = [
                        kCGImageSourceCreateThumbnailFromImageAlways: true,
                        kCGImageSourceThumbnailMaxPixelSize: 160,
                        kCGImageSourceCreateThumbnailWithTransform: true
                    ]
                    return CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
                }.value

                if Task.isCancelled { break }
                if let cgThumb {
                    let nsImg = NSImage(cgImage: cgThumb, size: NSSize(width: cgThumb.width, height: cgThumb.height))
                    await MainActor.run {
                        self?.thumbnails[url] = nsImg
                    }
                }
            }
        }
    }
}
