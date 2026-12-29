import Foundation

/// Writes structured, human-readable scan and sort logs to `~/Library/Logs/TagTeam/`
/// (maintaining `latest.log` for instant inspection) and optionally into the scanned photo folder.
public enum RunLogger {
    public static var logsDirectoryURL: URL {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return home
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("Logs", isDirectory: true)
            .appendingPathComponent("TagTeam", isDirectory: true)
    }

    public static var latestLogURL: URL {
        logsDirectoryURL.appendingPathComponent("latest.log", isDirectory: false)
    }

    /// Formats a comprehensive, easy-to-audit scan report separating matched, filtered-out, and undetected photos.
    public static func formatScanReport(
        inputFolder: URL,
        rawResults: [PhotoAnalysisResult],
        effectiveResults: [PhotoAnalysisResult],
        config: TagTeamConfig,
        totalDurationSeconds: Double,
        timestamp: Date = Date()
    ) -> String {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withFullDate, .withTime, .withSpaceBetweenDateAndTime, .withTimeZone]
        let dateString = iso.string(from: timestamp)

        let effectiveByURL = Dictionary(uniqueKeysWithValues: effectiveResults.map { ($0.sourceURL, $0) })

        var lines: [String] = []
        lines.append("================================================================================")
        lines.append("[\(dateString)] TagTeam Scan Report")
        lines.append("Folder           : \(inputFolder.path)")
        lines.append("Photos Scanned   : \(rawResults.count)  (total \(String(format: "%.2fs", totalDurationSeconds)))")
        lines.append("Confidence Min   : \(Int(round(config.minConfidence * 100)))% · Min Player Height: \(Int(round(config.minPlayerHeightFraction * 100)))% · Min Focus: \(config.minSharpness <= 0.005 ? "Off" : "\(Int(round(config.minSharpness * 100)))%")")
        lines.append("Decode Mode      : \(config.fastDecodeEnabled ? "Fast Hardware Decode (3200px)" : "Full Native Resolution") · Enhanced Pass: \(config.enableEnhancedSecondPass ? "On" : "Off")")
        lines.append("Burst Sync       : \(config.burstSyncEnabled ? String(format: "On (%.1fs window)", config.burstWindowSeconds) : "Off")")
        if !config.rosterFilter.isEmpty {
            let roster = config.rosterFilter.sorted(by: JerseyNumberParser.compareNumbers).joined(separator: ", ")
            lines.append("Roster Filter    : \(roster)")
        } else {
            lines.append("Roster Filter    : Off (0–99)")
        }
        if !config.teamJerseyColors.isEmpty {
            let colors = config.teamJerseyColors.map(\.hexString).joined(separator: ", ")
            lines.append("Team Color Filter: \(colors) (tolerance: \(Int(round(config.jerseyColorTolerance))))")
        } else {
            lines.append("Team Color Filter: Off")
        }
        lines.append("Multi-Player Mode: \(config.multiPlayerPolicy.displayName)")
        lines.append("--------------------------------------------------------------------------------")

        let total = rawResults.count
        let padWidth = max(2, String(total).count)

        var matchedCount = 0
        var filteredOnlyCount = 0
        var undetectedEntries: [(index: Int, result: PhotoAnalysisResult)] = []
        var countsByNumber: [String: Int] = [:]

        for (idx, raw) in rawResults.enumerated() {
            let numStr = String(format: "%0\(padWidth)d/%0\(padWidth)d", idx + 1, total)
            let name = raw.sourceURL.lastPathComponent
            let dims = raw.imageWidth > 0 ? "\(raw.imageWidth)x\(raw.imageHeight)" : "unknown"
            let dur = String(format: "%.2fs", raw.durationSeconds)
            let eff = effectiveByURL[raw.sourceURL] ?? raw

            if let err = raw.errorDescription {
                lines.append("[\(numStr)] \(name) · ERROR · \(err)")
                undetectedEntries.append((idx + 1, raw))
                continue
            }

            if eff.hasDetections {
                matchedCount += 1
                for num in eff.uniqueNumbers {
                    countsByNumber[num, default: 0] += 1
                }
                let foundSummary = eff.detections.map { formatDetection($0) }.joined(separator: ", ")
                // Also note if additional detections on this photo were filtered out by team color or roster
                let keptIDs = Set(eff.detections.map(\.id))
                let dropped = raw.detections.filter { !keptIDs.contains($0.id) }
                let droppedNote = dropped.isEmpty
                    ? ""
                    : " | FILTERED OUT: " + dropped.map { formatFilteredDetection($0, config: config) }.joined(separator: ", ")
                lines.append("[\(numStr)] \(name) (\(dims), \(dur), \(raw.detectedPlayerCount)p) · FOUND \(foundSummary)\(droppedNote)")
            } else if raw.hasDetections {
                filteredOnlyCount += 1
                let droppedNote = raw.detections.map { formatFilteredDetection($0, config: config) }.joined(separator: ", ")
                lines.append("[\(numStr)] \(name) (\(dims), \(dur), \(raw.detectedPlayerCount)p) · FILTERED OUT \(droppedNote) · NO MATCHING PLAYER")
            } else {
                lines.append("[\(numStr)] \(name) (\(dims), \(dur), \(raw.detectedPlayerCount)p) · NO NUMBER FOUND")
                undetectedEntries.append((idx + 1, raw))
            }
        }

        lines.append("--------------------------------------------------------------------------------")
        lines.append("Summary: \(matchedCount)/\(total) matched · \(filteredOnlyCount) filtered out by team/roster · \(undetectedEntries.count) no number found")

        if !countsByNumber.isEmpty {
            let folderList = countsByNumber.keys
                .sorted(by: JerseyNumberParser.compareNumbers)
                .map { "\(config.subfolderName(for: $0)) (\(countsByNumber[$0] ?? 0))" }
                .joined(separator: ", ")
            lines.append("Jersey Folders: \(folderList)")
        }

        if !undetectedEntries.isEmpty {
            lines.append("")
            lines.append("=== NO NUMBER FOUND (\(undetectedEntries.count) photos) ===")
            for entry in undetectedEntries {
                let r = entry.result
                let reason = r.errorDescription != nil
                    ? "error: \(r.errorDescription!)"
                    : (r.detectedPlayerCount == 0 ? "0 players detected" : "\(r.detectedPlayerCount) player(s) scanned, 0 numbers read")
                lines.append("  - \(r.sourceURL.lastPathComponent) [\(reason)] -> \(r.sourceURL.path)")
            }
        }

        lines.append("")
        return lines.joined(separator: "\n")
    }

    /// Formats a Sort & Tag execution section appended to the log.
    public static func formatSortSection(
        summary: SortBatchSummary,
        config: TagTeamConfig,
        timestamp: Date = Date()
    ) -> String {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withFullDate, .withTime, .withSpaceBetweenDateAndTime, .withTimeZone]
        let dateString = iso.string(from: timestamp)

        var lines: [String] = []
        lines.append("--------------------------------------------------------------------------------")
        lines.append("[\(dateString)] Sort & Tag Execution")
        lines.append("Action   : \(config.fileTransferMode.displayName) · Conflicts: \(config.conflictPolicy.displayName) · Metadata: \(config.metadataPolicy.displayName)")
        var extras: [String] = []
        if summary.filteredOutSkippedCount > 0 {
            extras.append("\(summary.filteredOutSkippedCount) filtered out")
        }
        if summary.skippedExistingFileCount > 0 {
            extras.append("\(summary.skippedExistingFileCount) existing skipped")
        }
        if summary.renamedFileCount > 0 {
            extras.append("\(summary.renamedFileCount) renamed")
        }
        let extraSuffix = extras.isEmpty ? "" : ", " + extras.joined(separator: ", ")
        lines.append(String(
            format: "Result   : %d photo(s) sorted (%d file(s) written across %d folder(s)), %d undetected left intact%@, %d failed (%.2fs)",
            summary.sortedPhotoCount,
            summary.totalFilesWritten,
            summary.createdFolders.count,
            summary.undetectedSkippedCount,
            extraSuffix,
            summary.failedCount,
            summary.totalDurationSeconds
        ))

        for outcome in summary.outcomes {
            let name = outcome.sourceURL.lastPathComponent
            if let err = outcome.errorDescription {
                lines.append("  FAILED   \(name) · \(err)")
            } else if outcome.filteredOut {
                lines.append("  FILTERED \(name) (filtered out by team color/roster — left intact)")
            } else if outcome.skippedUndetected {
                lines.append("  SKIPPED  \(name) (no number found — left intact)")
            } else if outcome.skippedExisting {
                lines.append("  EXISTS   \(name) -> \(outcome.assignedNumbers.map { config.subfolderName(for: $0) }.joined(separator: ", ")) (existing file kept untouched)")
            } else {
                let verb = config.fileTransferMode == .move ? "MOVED   " : "COPIED  "
                let targets = outcome.destinationURLs.map { "\($0.deletingLastPathComponent().lastPathComponent)/\($0.lastPathComponent)" }.joined(separator: ", ")
                let metaNote = outcome.metadataTagged ? " [metadata tagged]" : ""
                let renameNote = outcome.renamedCount > 0 ? " [\(outcome.renamedCount) renamed]" : ""
                let existNote = outcome.skippedExistingCount > 0 ? " [\(outcome.skippedExistingCount) existing skipped]" : ""
                lines.append("  \(verb) \(name) -> \(targets)\(metaNote)\(renameNote)\(existNote)")
            }
        }
        lines.append("")
        return lines.joined(separator: "\n")
    }

    /// Writes `content` to a timestamped log file in `~/Library/Logs/TagTeam/`, updates `latest.log`,
    /// and optionally writes `tagteam_log.txt` inside `folderForLocalCopy`.
    @discardableResult
    public static func saveLog(
        content: String,
        alsoSaveInFolder folderForLocalCopy: URL? = nil,
        timestamp: Date = Date()
    ) throws -> URL {
        let fm = FileManager.default
        let dir = logsDirectoryURL
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        let fileName = "tagteam-\(formatter.string(from: timestamp)).log"
        let sessionURL = dir.appendingPathComponent(fileName, isDirectory: false)

        try content.write(to: sessionURL, atomically: true, encoding: .utf8)
        try content.write(to: latestLogURL, atomically: true, encoding: .utf8)

        if let localFolder = folderForLocalCopy {
            let localURL = localFolder.appendingPathComponent("tagteam_log.txt", isDirectory: false)
            try content.write(to: localURL, atomically: true, encoding: .utf8)
        }

        return sessionURL
    }

    /// Appends `section` to an existing session log (plus `latest.log` and optional folder copy).
    public static func appendSection(
        _ section: String,
        to sessionLogURL: URL?,
        alsoSaveInFolder folderForLocalCopy: URL? = nil
    ) throws {
        var targets: [URL] = [latestLogURL]
        if let sessionLogURL, sessionLogURL != latestLogURL {
            targets.insert(sessionLogURL, at: 0)
        }
        if let localFolder = folderForLocalCopy {
            targets.append(localFolder.appendingPathComponent("tagteam_log.txt", isDirectory: false))
        }

        for url in targets {
            if FileManager.default.fileExists(atPath: url.path),
               let existing = try? String(contentsOf: url, encoding: .utf8) {
                try (existing + section).write(to: url, atomically: true, encoding: .utf8)
            } else {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try section.write(to: url, atomically: true, encoding: .utf8)
            }
        }
    }

    // MARK: - Formatting Helpers

    private static func formatDetection(_ det: JerseyDetection) -> String {
        let pct = Int(round(det.confidence * 100))
        let colorPart = det.jerseyColor.map { ", \($0.hexString)" } ?? ""
        let focusPart = det.source == .manual ? "" : ", focus \(Int(round(det.sharpnessScore * 100)))%"
        let star = det.isPrimarySubject ? " ★" : ""
        return "#\(det.number) (\(pct)%\(colorPart)\(focusPart), \(det.source.rawValue))\(star)"
    }

    private static func formatFilteredDetection(_ det: JerseyDetection, config: TagTeamConfig) -> String {
        let pct = Int(round(det.confidence * 100))
        let colorPart = det.jerseyColor.map { ", \($0.hexString)" } ?? ""
        var reasons: [String] = []
        if !config.rosterFilter.isEmpty && !config.rosterFilter.contains(det.number) {
            reasons.append("not in roster")
        }
        if !config.teamJerseyColors.isEmpty, let jc = det.jerseyColor,
           !jc.matches(anyOf: config.teamJerseyColors, tolerance: config.jerseyColorTolerance) {
            reasons.append("team color mismatch")
        }
        if reasons.isEmpty && config.multiPlayerPolicy == .primarySubjectOnly {
            reasons.append("secondary player")
        }
        let reasonText = reasons.isEmpty ? "filtered" : reasons.joined(separator: ", ")
        return "#\(det.number) (\(pct)%\(colorPart)) [\(reasonText)]"
    }
}
