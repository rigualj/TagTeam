import Foundation

/// Orchestrates concurrent local folder analysis and safe, APFS-clone-aware sorting & lossless metadata tagging.
public final class BatchSorter: Sendable {
    public let detector: JerseyDetector

    public init(detector: JerseyDetector = JerseyDetector()) {
        self.detector = detector
    }

    public static let jpegExtensions: Set<String> = ["jpg", "jpeg"]
    public static let extendedImageExtensions: Set<String> = ["jpg", "jpeg", "png", "heic", "tif", "tiff"]

    /// Discovers top-level image files in `folderURL`, sorted naturally like Finder.
    public func discoverImages(in folderURL: URL, includeAllImageFormats: Bool = false) throws -> [URL] {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folderURL.path, isDirectory: &isDir),
              isDir.boolValue else {
            throw TagTeamError.inputFolderNotFound(folderURL)
        }

        let allowed = includeAllImageFormats ? Self.extendedImageExtensions : Self.jpegExtensions
        let entries = try FileManager.default.contentsOfDirectory(
            at: folderURL,
            includingPropertiesForKeys: [.isRegularFileKey, .isHiddenKey],
            options: [.skipsHiddenFiles, .skipsSubdirectoryDescendants]
        )

        return entries
            .filter { url in
                let values = try? url.resourceValues(forKeys: [.isRegularFileKey])
                guard values?.isRegularFile == true else { return false }
                return allowed.contains(url.pathExtension.lowercased())
            }
            .sorted {
                $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
            }
    }

    /// Runs local Vision jersey detection concurrently across a folder (or explicit file subset).
    public func analyzeFolder(
        at inputFolder: URL,
        config: TagTeamConfig = TagTeamConfig(),
        onlyFiles: [URL]? = nil,
        maxConcurrency: Int? = nil,
        onProgress: (@Sendable (AnalysisProgress) -> Void)? = nil
    ) async throws -> [PhotoAnalysisResult] {
        let files: [URL]
        if let onlyFiles {
            files = onlyFiles
        } else {
            files = try discoverImages(
                in: inputFolder,
                includeAllImageFormats: config.includeAllImageFormats
            )
        }
        guard !files.isEmpty else {
            throw TagTeamError.noMatchingImagesFound(inputFolder)
        }

        // Vision runs best on Apple Silicon with 2–4 concurrent workers to avoid GPU/ANE memory pressure on 40MP+ JPEGs
        let workerLimit = max(1, min(maxConcurrency ?? 4, min(ProcessInfo.processInfo.activeProcessorCount, 4)))
        let total = files.count
        let detectorRef = self.detector
        // Keep all detected players during per-frame OCR when Burst Sync is enabled so adjacent frames
        // can bridge every player cleanly before optional primary-only narrowing.
        var perImageConfig = config
        if config.burstSyncEnabled {
            perImageConfig.multiPlayerPolicy = .allDetectedPlayers
        }
        let scanConfig = perImageConfig

        var results: [PhotoAnalysisResult] = []
        results.reserveCapacity(total)

        try await withThrowingTaskGroup(of: PhotoAnalysisResult.self) { group in
            var nextIndex = 0
            var completed = 0

            func enqueueNext() {
                guard nextIndex < total else { return }
                let fileURL = files[nextIndex]
                nextIndex += 1

                group.addTask {
                    try Task.checkCancellation()
                    let start = CFAbsoluteTimeGetCurrent()
                    do {
                        return try detectorRef.analyzeImage(at: fileURL, config: scanConfig)
                    } catch {
                        return PhotoAnalysisResult(
                            sourceURL: fileURL,
                            imageWidth: 0,
                            imageHeight: 0,
                            detectedPlayerCount: 0,
                            detections: [],
                            durationSeconds: CFAbsoluteTimeGetCurrent() - start,
                            errorDescription: error.localizedDescription
                        )
                    }
                }
            }

            for _ in 0..<min(workerLimit, total) {
                enqueueNext()
            }

            while let result = try await group.next() {
                completed += 1
                results.append(result)
                onProgress?(AnalysisProgress(
                    completed: completed,
                    total: total,
                    currentFileName: result.sourceURL.lastPathComponent,
                    latestResult: result
                ))
                enqueueNext()
            }
        }

        results.sort {
            $0.sourceURL.lastPathComponent.localizedStandardCompare($1.sourceURL.lastPathComponent) == .orderedAscending
        }

        if config.burstSyncEnabled && results.count >= 2 {
            results = BurstSyncEngine.synchronize(
                results: results,
                burstWindowSeconds: config.burstWindowSeconds
            )
            if config.multiPlayerPolicy == .primarySubjectOnly {
                for idx in results.indices {
                    if let primary = results[idx].detections.first(where: \.isPrimarySubject) {
                        results[idx].detections = [primary]
                    }
                }
            }
        }

        return results
    }

    /// Applies team jersey color, roster, and multi-player policies cleanly on top of raw (or burst-synced)
    /// analysis results, preserving original order and re-ranking the primary subject per photo.
    public static func applyFilters(
        to results: [PhotoAnalysisResult],
        config: TagTeamConfig
    ) -> [PhotoAnalysisResult] {
        let roster = config.rosterFilter
        let colors = config.teamJerseyColors
        let tol = config.jerseyColorTolerance

        return results.map { raw in
            var filtered = raw.detections.filter { det in
                if det.source == .manual { return true }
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

            if config.multiPlayerPolicy == .primarySubjectOnly {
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
    }

    /// Computes a collision-free destination URL (`photo_2.jpg`, `photo_3.jpg`, ...) when `.rename` policy is active.
    public static func uniqueDestinationURL(for desiredURL: URL, fileManager: FileManager = .default) -> (url: URL, wasRenamed: Bool) {
        guard fileManager.fileExists(atPath: desiredURL.path) else {
            return (desiredURL, false)
        }
        let folder = desiredURL.deletingLastPathComponent()
        let ext = desiredURL.pathExtension
        let stem = desiredURL.deletingPathExtension().lastPathComponent

        for suffix in 2...9999 {
            let fileName = ext.isEmpty ? "\(stem)_\(suffix)" : "\(stem)_\(suffix).\(ext)"
            let candidate = folder.appendingPathComponent(fileName, isDirectory: false)
            if !fileManager.fileExists(atPath: candidate.path) {
                return (candidate, true)
            }
        }
        let fallbackName = ext.isEmpty ? "\(stem)_\(UUID().uuidString.prefix(6))" : "\(stem)_\(UUID().uuidString.prefix(6)).\(ext)"
        return (folder.appendingPathComponent(fallbackName, isDirectory: false), true)
    }

    /// Sorts analyzed (and optionally user-edited) results into `<inputFolder>/<prefix><number>/` subfolders
    /// and applies the chosen lossless metadata and existing-file conflict policies. Undetected photos are left completely untouched.
    public func sortAndTag(
        results: [PhotoAnalysisResult],
        in inputFolder: URL,
        config: TagTeamConfig,
        filteredOutURLs: Set<URL> = [],
        onProgress: (@Sendable (SortProgress) -> Void)? = nil
    ) async throws -> SortBatchSummary {
        let startTime = CFAbsoluteTimeGetCurrent()
        let fm = FileManager.default
        let total = results.count

        var outcomes: [PhotoSortOutcome] = []
        outcomes.reserveCapacity(total)
        var createdFoldersSet: Set<URL> = []

        for (index, item) in results.enumerated() {
            try Task.checkCancellation()

            let assignedNumbers = item.uniqueNumbers
            guard !assignedNumbers.isEmpty else {
                let wasFiltered = filteredOutURLs.contains(item.sourceURL)
                outcomes.append(PhotoSortOutcome(
                    sourceURL: item.sourceURL,
                    assignedNumbers: [],
                    destinationURLs: [],
                    skippedUndetected: !wasFiltered,
                    filteredOut: wasFiltered,
                    skippedExisting: false,
                    skippedExistingCount: 0,
                    renamedCount: 0,
                    metadataTagged: false,
                    errorDescription: nil
                ))
                onProgress?(SortProgress(
                    completed: index + 1,
                    total: total,
                    currentFileName: item.sourceURL.lastPathComponent
                ))
                continue
            }

            do {
                var targetDirs: [URL] = []
                var desiredURLs: [URL] = []
                for num in assignedNumbers {
                    let dir = inputFolder.appendingPathComponent(config.subfolderName(for: num), isDirectory: true)
                    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
                    createdFoldersSet.insert(dir)
                    targetDirs.append(dir)
                    desiredURLs.append(dir.appendingPathComponent(item.sourceURL.lastPathComponent, isDirectory: false))
                }

                // Resolve destination URLs according to the explicit FileConflictPolicy
                var destURLsToWrite: [URL] = []
                var skippedExistingForPhoto = 0
                var renamedForPhoto = 0

                switch config.conflictPolicy {
                case .skipExisting:
                    for desired in desiredURLs {
                        if fm.fileExists(atPath: desired.path) {
                            skippedExistingForPhoto += 1
                        } else {
                            destURLsToWrite.append(desired)
                        }
                    }
                case .rename:
                    for desired in desiredURLs {
                        let resolved = Self.uniqueDestinationURL(for: desired, fileManager: fm)
                        if resolved.wasRenamed {
                            renamedForPhoto += 1
                        }
                        destURLsToWrite.append(resolved.url)
                    }
                case .overwrite:
                    destURLsToWrite = desiredURLs
                }

                if destURLsToWrite.isEmpty {
                    outcomes.append(PhotoSortOutcome(
                        sourceURL: item.sourceURL,
                        assignedNumbers: assignedNumbers,
                        destinationURLs: [],
                        skippedUndetected: false,
                        filteredOut: false,
                        skippedExisting: true,
                        skippedExistingCount: skippedExistingForPhoto,
                        renamedCount: 0,
                        metadataTagged: false,
                        errorDescription: nil
                    ))
                    onProgress?(SortProgress(
                        completed: index + 1,
                        total: total,
                        currentFileName: item.sourceURL.lastPathComponent
                    ))
                    continue
                }

                let shouldEmbedIPTC = (config.metadataPolicy == .embedLosslessIPTCAndEXIF || config.metadataPolicy == .embedAndXMP)
                let shouldWriteXMP = (config.metadataPolicy == .xmpSidecarOnly || config.metadataPolicy == .embedAndXMP)
                var didTagMetadata = false

                // Write first sorted destination (with lossless IPTC/EXIF injection if enabled)
                let firstDest = destURLsToWrite[0]
                if shouldEmbedIPTC {
                    try MetadataTagger.copyLosslesslyWithJerseyMetadata(
                        from: item.sourceURL,
                        to: firstDest,
                        numbers: assignedNumbers,
                        prefix: config.sanitizedFolderPrefix
                    )
                    didTagMetadata = true
                } else {
                    if config.conflictPolicy == .overwrite {
                        try? fm.removeItem(at: firstDest)
                    }
                    try fm.copyItem(at: item.sourceURL, to: firstDest)
                }

                // For additional player folders on multi-player shots, APFS copy-on-write clone from `firstDest`
                // so extra copies take 0 additional disk space AND already carry all lossless jersey tags!
                for secondaryDest in destURLsToWrite.dropFirst() {
                    if config.conflictPolicy == .overwrite {
                        try? fm.removeItem(at: secondaryDest)
                    }
                    try fm.copyItem(at: firstDest, to: secondaryDest)
                }

                if shouldWriteXMP {
                    for dest in destURLsToWrite {
                        _ = try MetadataTagger.writeXMPSidecar(
                            for: dest,
                            numbers: assignedNumbers,
                            prefix: config.sanitizedFolderPrefix
                        )
                    }
                    didTagMetadata = true
                }

                // Safe Move mode: only remove original when EVERY target folder received a fresh verified copy
                // (never delete the original if a conflict caused any destination to be skipped!)
                if config.fileTransferMode == .move,
                   skippedExistingForPhoto == 0,
                   destURLsToWrite.count == assignedNumbers.count,
                   destURLsToWrite.allSatisfy({ fm.fileExists(atPath: $0.path) }) {
                    try fm.removeItem(at: item.sourceURL)
                }

                outcomes.append(PhotoSortOutcome(
                    sourceURL: item.sourceURL,
                    assignedNumbers: assignedNumbers,
                    destinationURLs: destURLsToWrite,
                    skippedUndetected: false,
                    filteredOut: false,
                    skippedExisting: false,
                    skippedExistingCount: skippedExistingForPhoto,
                    renamedCount: renamedForPhoto,
                    metadataTagged: didTagMetadata,
                    errorDescription: nil
                ))
            } catch {
                outcomes.append(PhotoSortOutcome(
                    sourceURL: item.sourceURL,
                    assignedNumbers: assignedNumbers,
                    destinationURLs: [],
                    skippedUndetected: false,
                    filteredOut: false,
                    skippedExisting: false,
                    skippedExistingCount: 0,
                    renamedCount: 0,
                    metadataTagged: false,
                    errorDescription: error.localizedDescription
                ))
            }

            onProgress?(SortProgress(
                completed: index + 1,
                total: total,
                currentFileName: item.sourceURL.lastPathComponent
            ))
        }

        let sortedFolders = createdFoldersSet.sorted {
            $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
        }

        return SortBatchSummary(
            inputFolder: inputFolder,
            outcomes: outcomes,
            createdFolders: sortedFolders,
            totalDurationSeconds: CFAbsoluteTimeGetCurrent() - startTime
        )
    }
}
