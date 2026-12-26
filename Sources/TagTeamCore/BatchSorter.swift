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

    /// Sorts analyzed (and optionally user-edited) results into `<inputFolder>/<prefix><number>/` subfolders
    /// and applies the chosen lossless metadata policy. Undetected photos are left completely untouched.
    public func sortAndTag(
        results: [PhotoAnalysisResult],
        in inputFolder: URL,
        config: TagTeamConfig,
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
                outcomes.append(PhotoSortOutcome(
                    sourceURL: item.sourceURL,
                    assignedNumbers: [],
                    destinationURLs: [],
                    skippedUndetected: true,
                    skippedExisting: false,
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
                var destURLs: [URL] = []
                for num in assignedNumbers {
                    let dir = inputFolder.appendingPathComponent(config.subfolderName(for: num), isDirectory: true)
                    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
                    createdFoldersSet.insert(dir)
                    targetDirs.append(dir)
                    destURLs.append(dir.appendingPathComponent(item.sourceURL.lastPathComponent, isDirectory: false))
                }

                if config.skipExisting && destURLs.allSatisfy({ fm.fileExists(atPath: $0.path) }) {
                    outcomes.append(PhotoSortOutcome(
                        sourceURL: item.sourceURL,
                        assignedNumbers: assignedNumbers,
                        destinationURLs: destURLs,
                        skippedUndetected: false,
                        skippedExisting: true,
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
                let firstDest = destURLs[0]
                if shouldEmbedIPTC {
                    try MetadataTagger.copyLosslesslyWithJerseyMetadata(
                        from: item.sourceURL,
                        to: firstDest,
                        numbers: assignedNumbers,
                        prefix: config.sanitizedFolderPrefix
                    )
                    didTagMetadata = true
                } else {
                    try? fm.removeItem(at: firstDest)
                    try fm.copyItem(at: item.sourceURL, to: firstDest)
                }

                // For additional player folders on multi-player shots, APFS copy-on-write clone from `firstDest`
                // so extra copies take 0 additional disk space AND already carry all lossless jersey tags!
                for secondaryDest in destURLs.dropFirst() {
                    try? fm.removeItem(at: secondaryDest)
                    try fm.copyItem(at: firstDest, to: secondaryDest)
                }

                if shouldWriteXMP {
                    for dest in destURLs {
                        _ = try MetadataTagger.writeXMPSidecar(
                            for: dest,
                            numbers: assignedNumbers,
                            prefix: config.sanitizedFolderPrefix
                        )
                    }
                    didTagMetadata = true
                }

                // Safe Move mode: only remove original after ALL destination copies succeeded
                if config.fileTransferMode == .move && destURLs.allSatisfy({ fm.fileExists(atPath: $0.path) }) {
                    try fm.removeItem(at: item.sourceURL)
                }

                outcomes.append(PhotoSortOutcome(
                    sourceURL: item.sourceURL,
                    assignedNumbers: assignedNumbers,
                    destinationURLs: destURLs,
                    skippedUndetected: false,
                    skippedExisting: false,
                    metadataTagged: didTagMetadata,
                    errorDescription: nil
                ))
            } catch {
                outcomes.append(PhotoSortOutcome(
                    sourceURL: item.sourceURL,
                    assignedNumbers: assignedNumbers,
                    destinationURLs: [],
                    skippedUndetected: false,
                    skippedExisting: false,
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
