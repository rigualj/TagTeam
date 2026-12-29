import Foundation
import TagTeamCore

@main
struct TagTeamCLI {
    static func main() async {
        let args = Array(CommandLine.arguments.dropFirst())

        if args.isEmpty || args.contains("-h") || args.contains("--help") {
            printHelp()
            return
        }

        if args.first == "--version" || args.first == "-v" {
            print("tagteam 1.1.0")
            return
        }

        do {
            let parsed = try parseArguments(args)
            try await run(parsed)
        } catch let error as CLIError {
            fputs("Error: \(error.localizedDescription)\n", stderr)
            fputs("Run `tagteam --help` for usage.\n", stderr)
            exit(2)
        } catch {
            fputs("Error: \(error.localizedDescription)\n", stderr)
            exit(1)
        }
    }

    struct ParsedCommand {
        let inputFolder: URL
        let onlyFiles: [URL]?
        let config: TagTeamConfig
        let dryRun: Bool
        let jsonOutput: Bool
        let quiet: Bool
        let saveFolderLog: Bool
    }

    enum CLIError: LocalizedError {
        case missingInput
        case unknownFlag(String)
        case missingValue(String)
        case invalidValue(String, String)

        var errorDescription: String? {
            switch self {
            case .missingInput:
                return "Please specify a folder path or one or more image file paths."
            case .unknownFlag(let flag):
                return "Unknown option: \(flag)"
            case .missingValue(let flag):
                return "Missing value for option: \(flag)"
            case let .invalidValue(flag, detail):
                return "Invalid value for \(flag): \(detail)"
            }
        }
    }

    static func parseArguments(_ args: [String]) throws -> ParsedCommand {
        var inputPaths: [String] = []
        var config = TagTeamConfig()
        var dryRun = false
        var jsonOutput = false
        var quiet = false
        var saveFolderLog = false

        var i = 0
        func nextValue(for flag: String) throws -> String {
            i += 1
            guard i < args.count else { throw CLIError.missingValue(flag) }
            return args[i]
        }

        while i < args.count {
            let arg = args[i]
            switch arg {
            case "--roster", "-r":
                let val = try nextValue(for: arg)
                config.rosterFilter = JerseyNumberParser.parseRoster(val)

            case "--team-color":
                let val = try nextValue(for: arg)
                guard let color = JerseyColor(parsing: val) else {
                    throw CLIError.invalidValue(arg, "'\(val)'. Use a color name (lightblue, navy, red, maroon, purple, white, black) or #RRGGBB.")
                }
                config.teamJerseyColors.append(color)

            case "--libero-color":
                let val = try nextValue(for: arg)
                guard let color = JerseyColor(parsing: val) else {
                    throw CLIError.invalidValue(arg, "'\(val)'. Use a color name or #RRGGBB.")
                }
                config.teamJerseyColors.append(color)

            case "--color-tolerance":
                let val = try nextValue(for: arg)
                guard let num = Double(val), num >= 12.0, num <= 50.0 else {
                    throw CLIError.invalidValue(arg, "'\(val)'. Expected 12–50 (default 28).")
                }
                config.jerseyColorTolerance = num

            case "--prefix":
                config.folderPrefix = try nextValue(for: arg)

            case "--mode", "-m":
                let val = try nextValue(for: arg)
                guard let mode = FileTransferMode.parse(val) else {
                    throw CLIError.invalidValue(arg, "'\(val)'. Use copy (default) or move.")
                }
                config.fileTransferMode = mode

            case "--primary-only":
                config.multiPlayerPolicy = .primarySubjectOnly

            case "--multi-player":
                let val = try nextValue(for: arg)
                guard let policy = MultiPlayerPolicy.parse(val) else {
                    throw CLIError.invalidValue(arg, "'\(val)'. Use all (default) or primary.")
                }
                config.multiPlayerPolicy = policy

            case "--metadata":
                let val = try nextValue(for: arg)
                guard let policy = MetadataTagPolicy.parse(val) else {
                    throw CLIError.invalidValue(arg, "'\(val)'. Use iptc (default), xmp, both, or none.")
                }
                config.metadataPolicy = policy

            case "--min-confidence", "-c":
                let val = try nextValue(for: arg)
                guard let num = Double(val) else {
                    throw CLIError.invalidValue(arg, "'\(val)'. Expected 0.15–0.95 or 15–95.")
                }
                let normalized = num > 1.0 ? num / 100.0 : num
                guard normalized >= 0.15 && normalized <= 0.95 else {
                    throw CLIError.invalidValue(arg, "'\(val)'. Expected 0.15–0.95 or 15–95.")
                }
                config.minConfidence = normalized

            case "--min-player-height":
                let val = try nextValue(for: arg)
                guard let num = Double(val), num >= 0.04, num <= 0.40 else {
                    throw CLIError.invalidValue(arg, "'\(val)'. Expected 0.04–0.40.")
                }
                config.minPlayerHeightFraction = num

            case "--no-enhanced-pass":
                config.enableEnhancedSecondPass = false

            case "--full-res-decode":
                config.fastDecodeEnabled = false

            case "--no-burst-sync":
                config.burstSyncEnabled = false

            case "--burst-window":
                let val = try nextValue(for: arg)
                guard let num = Double(val), num >= 0.3, num <= 5.0 else {
                    throw CLIError.invalidValue(arg, "'\(val)'. Expected 0.3–5.0 seconds (default 1.8).")
                }
                config.burstWindowSeconds = num

            case "--save-folder-log":
                saveFolderLog = true

            case "--all-formats":
                config.includeAllImageFormats = true

            case "--skip-existing":
                config.conflictPolicy = .skipExisting

            case "--on-conflict":
                let val = try nextValue(for: arg)
                guard let policy = FileConflictPolicy.parse(val) else {
                    throw CLIError.invalidValue(arg, "'\(val)'. Use skip (safe default), rename, or overwrite.")
                }
                config.conflictPolicy = policy

            case "--dry-run", "--analyze-only":
                dryRun = true

            case "--json":
                jsonOutput = true

            case "--quiet":
                quiet = true

            default:
                if arg.hasPrefix("-") {
                    throw CLIError.unknownFlag(arg)
                } else {
                    inputPaths.append(arg)
                }
            }
            i += 1
        }

        guard !inputPaths.isEmpty else {
            throw CLIError.missingInput
        }

        let resolvedURLs = inputPaths.map { raw in
            URL(fileURLWithPath: NSString(string: raw).expandingTildeInPath).standardizedFileURL
        }

        let inputFolder: URL
        let onlyFiles: [URL]?
        if resolvedURLs.count == 1 {
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: resolvedURLs[0].path, isDirectory: &isDir), isDir.boolValue {
                inputFolder = resolvedURLs[0]
                onlyFiles = nil
            } else {
                inputFolder = resolvedURLs[0].deletingLastPathComponent()
                onlyFiles = resolvedURLs
            }
        } else {
            inputFolder = resolvedURLs[0].deletingLastPathComponent()
            onlyFiles = resolvedURLs
        }

        return ParsedCommand(
            inputFolder: inputFolder,
            onlyFiles: onlyFiles,
            config: config,
            dryRun: dryRun,
            jsonOutput: jsonOutput,
            quiet: quiet,
            saveFolderLog: saveFolderLog
        )
    }

    static func run(_ cmd: ParsedCommand) async throws {
        let sorter = BatchSorter()

        if !cmd.quiet && !cmd.jsonOutput {
            print("TagTeam · Local Sports Jersey Number Analyzer")
            print("  Source   : \(cmd.inputFolder.path)")
            print("  Mode     : \(cmd.dryRun ? "Analyze Only (Dry Run)" : cmd.config.fileTransferMode.displayName)")
            print("  Conflicts: \(cmd.config.conflictPolicy.displayName)")
            print("  Routing  : \(cmd.config.multiPlayerPolicy.displayName) · prefix '\(cmd.config.sanitizedFolderPrefix)'")
            print("  Burst    : \(cmd.config.burstSyncEnabled ? String(format: "Sync On (%.1fs window)", cmd.config.burstWindowSeconds) : "Off")")
            print("  Metadata : \(cmd.config.metadataPolicy.displayName)")
            if !cmd.config.rosterFilter.isEmpty {
                let list = cmd.config.rosterFilter.sorted(by: JerseyNumberParser.compareNumbers).joined(separator: ", ")
                print("  Roster   : \(list)")
            }
            if !cmd.config.teamJerseyColors.isEmpty {
                let list = cmd.config.teamJerseyColors.map(\.hexString).joined(separator: ", ")
                print("  Colors   : \(list) (tolerance: \(Int(round(cmd.config.jerseyColorTolerance))))")
            }
            print("")
        }

        // Scan without team/roster filtering so we can accurately report Matched vs Filtered Out vs Undetected
        var scanConfig = cmd.config
        scanConfig.rosterFilter = []
        scanConfig.teamJerseyColors = []
        scanConfig.multiPlayerPolicy = .allDetectedPlayers

        let scanStart = CFAbsoluteTimeGetCurrent()
        let rawResults = try await sorter.analyzeFolder(
            at: cmd.inputFolder,
            config: scanConfig,
            onlyFiles: cmd.onlyFiles
        ) { progress in
            guard !cmd.quiet && !cmd.jsonOutput else { return }
            let raw = progress.latestResult
            let eff = BatchSorter.applyFilters(to: [raw], config: cmd.config).first ?? raw
            if let err = raw.errorDescription {
                fputs("  [\(progress.completed)/\(progress.total)] ERROR \(progress.currentFileName): \(err)\n", stderr)
            } else if eff.hasDetections {
                let tags = eff.detections.map { det in
                    let star = det.isPrimarySubject ? "*" : ""
                    return "#\(det.number)\(star) (\(Int(round(det.confidence * 100)))%)"
                }.joined(separator: ", ")
                print("  [\(progress.completed)/\(progress.total)] \(progress.currentFileName) → \(tags)")
            } else if raw.hasDetections {
                let dropped = raw.detections.map { "#\($0.number)" }.joined(separator: ", ")
                print("  [\(progress.completed)/\(progress.total)] \(progress.currentFileName) → (filtered out: \(dropped))")
            } else {
                print("  [\(progress.completed)/\(progress.total)] \(progress.currentFileName) → (undetected · \(raw.detectedPlayerCount) player\(raw.detectedPlayerCount == 1 ? "" : "s") scanned)")
            }
        }
        let scanDuration = CFAbsoluteTimeGetCurrent() - scanStart
        let results = BatchSorter.applyFilters(to: rawResults, config: cmd.config)

        let rawByURL = Dictionary(uniqueKeysWithValues: rawResults.map { ($0.sourceURL, $0) })
        let filteredOutURLs = Set(results.compactMap { eff -> URL? in
            guard !eff.hasDetections, rawByURL[eff.sourceURL]?.hasDetections == true else { return nil }
            return eff.sourceURL
        })

        if !cmd.quiet && !cmd.jsonOutput && cmd.config.burstSyncEnabled {
            let burstUpdates = results.compactMap { res -> (String, [String])? in
                let synced = res.detections.filter { $0.source == .burstPropagated }.map { "#\($0.number)" }
                return synced.isEmpty ? nil : (res.sourceURL.lastPathComponent, synced)
            }
            if !burstUpdates.isEmpty {
                let totalSynced = burstUpdates.reduce(0) { $0 + $1.1.count }
                print("")
                print("Burst Sequence Sync bridged \(totalSynced) detection(s) across \(burstUpdates.count) frame(s):")
                for (name, nums) in burstUpdates {
                    print("  ↻ \(name) → +\(nums.joined(separator: ", "))")
                }
            }
        }

        let logContent = RunLogger.formatScanReport(
            inputFolder: cmd.inputFolder,
            rawResults: rawResults,
            effectiveResults: results,
            config: cmd.config,
            totalDurationSeconds: scanDuration
        )
        let savedLogURL = try? RunLogger.saveLog(
            content: logContent,
            alsoSaveInFolder: cmd.saveFolderLog ? cmd.inputFolder : nil
        )

        if cmd.jsonOutput {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(results)
            if let text = String(data: data, encoding: .utf8) {
                print(text)
            }
            return
        }

        let matchedCount = results.filter(\.hasDetections).count
        let filteredOutCount = filteredOutURLs.count
        let undetectedCount = results.count - matchedCount - filteredOutCount

        if cmd.dryRun {
            if !cmd.quiet {
                var countsByNumber: [String: Int] = [:]
                for res in results {
                    for num in res.uniqueNumbers {
                        countsByNumber[num, default: 0] += 1
                    }
                }
                print("")
                let breakdown = filteredOutCount > 0
                    ? "\(matchedCount) matched · \(filteredOutCount) filtered out · \(undetectedCount) undetected (of \(results.count) photos)"
                    : "\(matchedCount) matched · \(undetectedCount) undetected (of \(results.count) photos)"
                print("Analysis summary: \(breakdown).")
                for num in countsByNumber.keys.sorted(by: JerseyNumberParser.compareNumbers) {
                    print("  \(cmd.config.subfolderName(for: num))/ : \(countsByNumber[num] ?? 0) photo(s)")
                }
            }
            return
        }

        let summary = try await sorter.sortAndTag(
            results: results,
            in: cmd.inputFolder,
            config: cmd.config,
            filteredOutURLs: filteredOutURLs
        )
        let sortSection = RunLogger.formatSortSection(summary: summary, config: cmd.config)
        try? RunLogger.appendSection(
            sortSection,
            to: savedLogURL,
            alsoSaveInFolder: cmd.saveFolderLog ? cmd.inputFolder : nil
        )

        if !cmd.quiet {
            print("")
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
            let extraPart = extras.isEmpty ? "" : ", " + extras.joined(separator: ", ")
            print(String(
                format: "Done in %.2fs — sorted %d photo(s) (%d file(s) across %d jersey folder(s)), %d undetected left intact%@, %d failed.",
                summary.totalDurationSeconds,
                summary.sortedPhotoCount,
                summary.totalFilesWritten,
                summary.createdFolders.count,
                summary.undetectedSkippedCount,
                extraPart,
                summary.failedCount
            ))
            for folder in summary.createdFolders {
                print("  \(folder.path)")
            }
        }

        if summary.failedCount > 0 {
            exit(1)
        }
    }

    static func printHelp() {
        print("""
        TagTeam — Local macOS sports jersey number analyzer, folder sorter & lossless metadata tagger

        USAGE:
          tagteam <folder|image...> [options]

        OPTIONS:
          -r, --roster <list>        Optional comma-separated team jersey roster (e.g. "2,4,7,12,15")
              --team-color <color>   Filter to your team's jersey color (name or #RRGGBB; repeatable)
              --libero-color <color> Add a contrasting Libero jersey color to keep alongside --team-color
              --color-tolerance <n>  Perceptual color tolerance 12–50 (default: 28 Balanced)
              --prefix <name>        Subfolder prefix (default: "jersey_" -> jersey_12/)
          -m, --mode <copy|move>     copy (safe APFS clone, default) or move matched files
              --primary-only         Sort only by the largest/sharpest detected player
              --metadata <policy>    iptc (lossless IPTC/EXIF, default), xmp, both, or none
          -c, --min-confidence <n>   Minimum OCR confidence 0.15–0.95 or 15–95 (default: 0.42)
              --min-player-height <n> Ignore distant players shorter than fraction of frame (default: 0.09)
              --no-enhanced-pass     Disable contrast-enhanced second OCR pass
              --full-res-decode      Decode full native JPEG resolution instead of 3200px fast decode
              --no-burst-sync        Disable deterministic EXIF burst sequence propagation
              --burst-window <sec>   Max seconds between consecutive burst frames (0.3–5.0, default: 1.8)
              --save-folder-log      Also save tagteam_log.txt inside the scanned photo folder
              --all-formats          Include PNG, HEIC, and TIFF in addition to JPEG
              --on-conflict <mode>   Existing file policy: skip (safe default), rename (_2), or overwrite
              --skip-existing        Alias for --on-conflict skip
              --dry-run              Analyze photos and report detected numbers without moving/copying
              --json                 Output structured JSON detections
              --quiet                Suppress progress output
          -v, --version              Show version
          -h, --help                 Show this help text

        EXAMPLES:
          tagteam ~/Photos/VolleyballTournament --dry-run
          tagteam ~/Photos/VolleyballTournament --roster "2,4,7,12,15,22"
          tagteam ~/Photos/VolleyballTournament --mode copy --metadata iptc
        """)
    }
}
