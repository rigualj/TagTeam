import CoreGraphics
import Foundation
import ImageIO
@testable import TagTeamCore
import Testing
import UniformTypeIdentifiers

@Suite("TagTeam Core Pipeline")
struct TagTeamCoreTests {
    @Test("JerseyNumberParser parses rosters, strict digits, OCR lookalikes, and rejects non-jersey text")
    func parserRules() {
        #expect(JerseyNumberParser.parseRoster("2, 4, 7, #12 00 15") == Set(["2", "4", "7", "12", "00", "15"]))
        #expect(JerseyNumberParser.normalizeStrictDigits("00") == "00")
        #expect(JerseyNumberParser.normalizeStrictDigits("0") == "0")
        #expect(JerseyNumberParser.normalizeStrictDigits("07") == "7")
        #expect(JerseyNumberParser.normalizeStrictDigits("99") == "99")
        #expect(JerseyNumberParser.normalizeStrictDigits("100") == nil)

        // Pure digits
        #expect(JerseyNumberParser.extractFromOCRCandidate("12")?.number == "12")
        #expect(JerseyNumberParser.extractFromOCRCandidate(" 1 2 ")?.number == "12")
        #expect(JerseyNumberParser.extractFromOCRCandidate("#7")?.number == "7")

        // Careful lookalike rescue (only when paired with a real digit)
        #expect(JerseyNumberParser.extractFromOCRCandidate("1O")?.number == "10")
        #expect(JerseyNumberParser.extractFromOCRCandidate("l2")?.number == "12")

        // Must reject words, years, 3+ digits, court signs
        #expect(JerseyNumberParser.extractFromOCRCandidate("GO") == nil)
        #expect(JerseyNumberParser.extractFromOCRCandidate("IN") == nil)
        #expect(JerseyNumberParser.extractFromOCRCandidate("II") == nil)
        #expect(JerseyNumberParser.extractFromOCRCandidate("2026") == nil)
        #expect(JerseyNumberParser.extractFromOCRCandidate("COURT 4") == nil)
        #expect(JerseyNumberParser.extractFromOCRCandidate("MIZUNO") == nil)
    }

    @Test("JerseyColor perceptual gym distance matches same team across shadows and rejects opposing teams")
    func perceptualJerseyColorMatching() {
        let kokoroBright = JerseyColor(red: 145, green: 195, blue: 225) // Bright light blue (#4)
        let kokoroShadow = JerseyColor(red: 78, green: 112, blue: 136)  // Shadowed light blue (#9)
        let opponentMaroon = JerseyColor(red: 112, green: 34, blue: 44) // Opponent maroon (#2)
        let opponentPurple = JerseyColor(red: 72, green: 45, blue: 112) // Opponent purple (#1)
        let farCourtPink = JerseyColor(red: 235, green: 115, blue: 165) // Far-court pink (#13)
        let whiteLibero = JerseyColor(red: 242, green: 242, blue: 244)
        let blackOpponent = JerseyColor(red: 22, green: 22, blue: 26)

        // Bright vs shadowed same-team jersey must match at Balanced tolerance (28)
        #expect(kokoroShadow.matches(anyOf: [kokoroBright], tolerance: 28.0))
        // Opposing teams must be cleanly rejected
        #expect(!opponentMaroon.matches(anyOf: [kokoroBright], tolerance: 28.0))
        #expect(!opponentPurple.matches(anyOf: [kokoroBright], tolerance: 28.0))
        #expect(!farCourtPink.matches(anyOf: [kokoroBright], tolerance: 28.0))
        // White Libero + Powder Blue team matches Libero while rejecting black opponent
        #expect(whiteLibero.matches(anyOf: [kokoroBright, whiteLibero], tolerance: 28.0))
        #expect(!blackOpponent.matches(anyOf: [kokoroBright, whiteLibero], tolerance: 28.0))

        // Dim convention-hall powder blue (#41617A) must match bright & shadowed teammates while rejecting shadowed white/beige opponents (#746963)
        let hallBlue = JerseyColor(red: 0x41, green: 0x61, blue: 0x7A)
        let brightBlue = JerseyColor(red: 0x95, green: 0xC1, blue: 0xD1)
        let shadowWhiteOpponent = JerseyColor(red: 0x74, green: 0x69, blue: 0x63)
        #expect(brightBlue.matches(anyOf: [hallBlue], tolerance: 28.0))
        #expect(!shadowWhiteOpponent.matches(anyOf: [hallBlue], tolerance: 28.0))
    }

    @Test("MetadataTagger losslessly injects IPTC keywords while preserving existing keywords and camera EXIF")
    func losslessIPTCMergeAndXMP() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("TagTeamMetaTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let srcURL = tempDir.appendingPathComponent("volleyball.jpg")
        try writeSyntheticJPEG(
            to: srcURL,
            width: 320,
            height: 240,
            existingKeywords: ["ClubVolleyball", "Austin"],
            cameraModel: "ILCE-6700"
        )

        let outURL = tempDir.appendingPathComponent("volleyball_tagged.jpg")
        try MetadataTagger.copyLosslesslyWithJerseyMetadata(
            from: srcURL,
            to: outURL,
            numbers: ["4", "12"],
            prefix: "jersey_"
        )

        let keywords = MetadataTagger.readIPTCKeywords(from: outURL)
        #expect(keywords.contains("ClubVolleyball"))
        #expect(keywords.contains("Austin"))
        #expect(keywords.contains("jersey_4"))
        #expect(keywords.contains("#4"))
        #expect(keywords.contains("jersey_12"))
        #expect(keywords.contains("#12"))

        // Verify original camera EXIF/TIFF survived intact
        let src = try #require(CGImageSourceCreateWithURL(outURL as CFURL, nil))
        let props = try #require(CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any])
        let tiff = try #require(props[kCGImagePropertyTIFFDictionary] as? [CFString: Any])
        #expect((tiff[kCGImagePropertyTIFFModel] as? String) == "ILCE-6700")

        // Verify XMP sidecar generation
        let xmpURL = try MetadataTagger.writeXMPSidecar(for: outURL, numbers: ["4", "12"])
        let xmpText = try String(contentsOf: xmpURL, encoding: .utf8)
        #expect(xmpText.contains("<rdf:li>jersey_12</rdf:li>"))
        #expect(xmpText.contains("<rdf:li>#4</rdf:li>"))
    }

    @Test("BatchSorter sorts multi-player shots into every player folder and leaves undetected photos intact")
    func batchSorterCopyAndMoveModes() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("TagTeamSortTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let multiURL = tempDir.appendingPathComponent("action_01.jpg")
        let undetectedURL = tempDir.appendingPathComponent("bench_02.jpg")
        try writeSyntheticJPEG(to: multiURL, width: 200, height: 150)
        try writeSyntheticJPEG(to: undetectedURL, width: 200, height: 150)

        let analyzedResults = [
            PhotoAnalysisResult(
                sourceURL: multiURL,
                imageWidth: 200,
                imageHeight: 150,
                detectedPlayerCount: 2,
                detections: [
                    JerseyDetection(number: "12", confidence: 0.92, isPrimarySubject: true),
                    JerseyDetection(number: "4", confidence: 0.85, isPrimarySubject: false)
                ],
                durationSeconds: 0.1
            ),
            PhotoAnalysisResult(
                sourceURL: undetectedURL,
                imageWidth: 200,
                imageHeight: 150,
                detectedPlayerCount: 1,
                detections: [],
                durationSeconds: 0.1
            )
        ]

        let sorter = BatchSorter()
        var copyConfig = TagTeamConfig()
        copyConfig.fileTransferMode = .copyClone
        copyConfig.metadataPolicy = .embedLosslessIPTCAndEXIF

        let copySummary = try await sorter.sortAndTag(
            results: analyzedResults,
            in: tempDir,
            config: copyConfig
        )

        #expect(copySummary.sortedPhotoCount == 1)
        #expect(copySummary.totalFilesWritten == 2)
        #expect(copySummary.undetectedSkippedCount == 1)
        #expect(copySummary.failedCount == 0)

        let j4File = tempDir.appendingPathComponent("jersey_4/action_01.jpg")
        let j12File = tempDir.appendingPathComponent("jersey_12/action_01.jpg")
        #expect(FileManager.default.fileExists(atPath: j4File.path))
        #expect(FileManager.default.fileExists(atPath: j12File.path))
        // Copy mode leaves both originals intact
        #expect(FileManager.default.fileExists(atPath: multiURL.path))
        #expect(FileManager.default.fileExists(atPath: undetectedURL.path))
        // Both copies carry full IPTC keywords
        #expect(MetadataTagger.readIPTCKeywords(from: j4File).contains("jersey_12"))
        #expect(MetadataTagger.readIPTCKeywords(from: j12File).contains("jersey_4"))
    }

    @Test("RunLogger formats matched, filtered-out, and undetected photo sections clearly")
    func runLoggerFormatting() {
        let folder = URL(fileURLWithPath: "/tmp/VolleyballMatch")
        let photo1 = folder.appendingPathComponent("DSC0001.JPG")
        let photo2 = folder.appendingPathComponent("DSC0002.JPG")
        let photo3 = folder.appendingPathComponent("DSC0003.JPG")

        let det4 = JerseyDetection(
            number: "4",
            confidence: 1.0,
            jerseyColor: JerseyColor(red: 134, green: 187, blue: 224),
            sharpnessScore: 0.78,
            isPrimarySubject: true,
            source: .poseTorsoOCR
        )
        let detOpp2 = JerseyDetection(
            number: "2",
            confidence: 0.96,
            jerseyColor: JerseyColor(red: 110, green: 34, blue: 44),
            sharpnessScore: 0.70,
            isPrimarySubject: true,
            source: .poseTorsoOCR
        )

        let rawResults = [
            PhotoAnalysisResult(sourceURL: photo1, imageWidth: 3200, imageHeight: 2133, detectedPlayerCount: 3, detections: [det4], durationSeconds: 0.35),
            PhotoAnalysisResult(sourceURL: photo2, imageWidth: 3200, imageHeight: 2133, detectedPlayerCount: 2, detections: [detOpp2], durationSeconds: 0.31),
            PhotoAnalysisResult(sourceURL: photo3, imageWidth: 3200, imageHeight: 2133, detectedPlayerCount: 2, detections: [], durationSeconds: 0.28)
        ]
        let effectiveResults = [
            rawResults[0],
            PhotoAnalysisResult(sourceURL: photo2, imageWidth: 3200, imageHeight: 2133, detectedPlayerCount: 2, detections: [], durationSeconds: 0.31),
            rawResults[2]
        ]

        var cfg = TagTeamConfig()
        cfg.teamJerseyColors = [JerseyColor(red: 134, green: 187, blue: 224)]

        let report = RunLogger.formatScanReport(
            inputFolder: folder,
            rawResults: rawResults,
            effectiveResults: effectiveResults,
            config: cfg,
            totalDurationSeconds: 0.94
        )

        #expect(report.contains("DSC0001.JPG"))
        #expect(report.contains("FOUND #4"))
        #expect(report.contains("FILTERED OUT #2"))
        #expect(report.contains("team color mismatch"))
        #expect(report.contains("DSC0003.JPG"))
        #expect(report.contains("NO NUMBER FOUND"))
        #expect(report.contains("=== NO NUMBER FOUND (1 photos) ==="))
    }

    @Test("BurstSyncEngine bidirectionally bridges burst frames and rejects separate plays or mismatched opponent colors")
    func burstSequenceSync() {
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
        let teamBlue = JerseyColor(red: 72, green: 112, blue: 140)
        let teamBlueShadow = JerseyColor(red: 58, green: 96, blue: 122)
        let opponentOrange = JerseyColor(red: 215, green: 92, blue: 32)

        let player1Box = NormalizedRect(x: 0.12, y: 0.20, width: 0.22, height: 0.55)
        let player1Torso = NormalizedRect(x: 0.15, y: 0.28, width: 0.16, height: 0.24)
        let player7Box = NormalizedRect(x: 0.58, y: 0.22, width: 0.24, height: 0.56)
        let player7Torso = NormalizedRect(x: 0.61, y: 0.30, width: 0.18, height: 0.24)

        // Frame 1 (t = 0.0s): OCR reads #7, while #1 is detected as an unidentified same-color player
        let frame1 = PhotoAnalysisResult(
            sourceURL: URL(fileURLWithPath: "/tmp/JWW02200.jpg"),
            imageWidth: 3200,
            imageHeight: 2133,
            captureDate: baseDate,
            detectedPlayerCount: 2,
            detections: [
                JerseyDetection(
                    number: "7",
                    confidence: 0.90,
                    personBox: player7Box,
                    torsoBox: player7Torso,
                    jerseyColor: teamBlue,
                    sharpnessScore: 0.72,
                    isPrimarySubject: true,
                    source: .poseTorsoOCR
                )
            ],
            unidentifiedPlayers: [
                UnidentifiedPlayer(
                    personBox: player1Box,
                    torsoBox: player1Torso,
                    jerseyColor: teamBlue,
                    sharpnessScore: 0.78
                )
            ],
            durationSeconds: 0.3
        )

        // Frame 2 (t = 0.2s): Next burst frame — OCR reads #1, while #7's torso is obscured by an arm
        let frame2 = PhotoAnalysisResult(
            sourceURL: URL(fileURLWithPath: "/tmp/JWW02201.jpg"),
            imageWidth: 3200,
            imageHeight: 2133,
            captureDate: baseDate.addingTimeInterval(0.2),
            detectedPlayerCount: 2,
            detections: [
                JerseyDetection(
                    number: "1",
                    confidence: 0.86,
                    personBox: NormalizedRect(x: 0.13, y: 0.21, width: 0.22, height: 0.55),
                    torsoBox: NormalizedRect(x: 0.16, y: 0.29, width: 0.16, height: 0.24),
                    jerseyColor: teamBlueShadow,
                    sharpnessScore: 0.80,
                    isPrimarySubject: true,
                    source: .anchoredDigitBlob
                )
            ],
            unidentifiedPlayers: [
                UnidentifiedPlayer(
                    personBox: NormalizedRect(x: 0.59, y: 0.23, width: 0.24, height: 0.55),
                    torsoBox: NormalizedRect(x: 0.62, y: 0.31, width: 0.18, height: 0.24),
                    jerseyColor: teamBlueShadow,
                    sharpnessScore: 0.70
                )
            ],
            durationSeconds: 0.3
        )

        // Frame 3 (t = 0.4s): An ORANGE opponent crosses in front of Player #1's exact screen spot — must NOT inherit #1!
        let frame3 = PhotoAnalysisResult(
            sourceURL: URL(fileURLWithPath: "/tmp/JWW02202.jpg"),
            imageWidth: 3200,
            imageHeight: 2133,
            captureDate: baseDate.addingTimeInterval(0.4),
            detectedPlayerCount: 1,
            detections: [],
            unidentifiedPlayers: [
                UnidentifiedPlayer(
                    personBox: player1Box,
                    torsoBox: player1Torso,
                    jerseyColor: opponentOrange,
                    sharpnessScore: 0.75
                )
            ],
            durationSeconds: 0.3
        )

        // Frame 4 (t = 6.0s): Separate play outside burst window — must NOT inherit #1 or #7!
        let frame4 = PhotoAnalysisResult(
            sourceURL: URL(fileURLWithPath: "/tmp/JWW02203.jpg"),
            imageWidth: 3200,
            imageHeight: 2133,
            captureDate: baseDate.addingTimeInterval(6.0),
            detectedPlayerCount: 1,
            detections: [],
            unidentifiedPlayers: [
                UnidentifiedPlayer(
                    personBox: player1Box,
                    torsoBox: player1Torso,
                    jerseyColor: teamBlue,
                    sharpnessScore: 0.75
                )
            ],
            durationSeconds: 0.3
        )

        let synced = BurstSyncEngine.synchronize(
            results: [frame1, frame2, frame3, frame4],
            burstWindowSeconds: 1.8
        )

        // Frame 1 should now have both #7 (direct OCR) and #1 (backward burst-synced)
        #expect(Set(synced[0].uniqueNumbers) == Set(["1", "7"]))
        #expect(synced[0].detections.first(where: { $0.number == "1" })?.source == .burstPropagated)
        #expect(synced[0].detections.first(where: { $0.number == "7" })?.source == .poseTorsoOCR)

        // Frame 2 should now have both #1 (direct OCR) and #7 (forward burst-synced)
        #expect(Set(synced[1].uniqueNumbers) == Set(["1", "7"]))
        #expect(synced[1].detections.first(where: { $0.number == "7" })?.source == .burstPropagated)
        #expect(synced[1].detections.first(where: { $0.number == "1" })?.source == .anchoredDigitBlob)

        // Frame 3 (orange opponent) must NOT inherit blue team's #1
        #expect(synced[2].detections.isEmpty)

        // Frame 4 (6.0s later, separate play) must NOT inherit #1
        #expect(synced[3].detections.isEmpty)
    }

    @Test("FileConflictPolicy protects hand-edited destination files with skip (default), rename (_2), and explicit overwrite")
    func fileConflictPolicies() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("TagTeamConflictTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let srcURL = tempDir.appendingPathComponent("match_01.jpg")
        try writeSyntheticJPEG(to: srcURL, width: 200, height: 150)

        let existingDir = tempDir.appendingPathComponent("jersey_7", isDirectory: true)
        try FileManager.default.createDirectory(at: existingDir, withIntermediateDirectories: true)
        let existingDest = existingDir.appendingPathComponent("match_01.jpg")
        let handEditedSentinel = Data("HAND-EDITED-LIGHTROOM-COPY".utf8)
        try handEditedSentinel.write(to: existingDest)

        let analyzed = [
            PhotoAnalysisResult(
                sourceURL: srcURL,
                imageWidth: 200,
                imageHeight: 150,
                detectedPlayerCount: 1,
                detections: [JerseyDetection(number: "7", confidence: 0.95, isPrimarySubject: true)],
                durationSeconds: 0.1
            )
        ]

        let sorter = BatchSorter()

        // 1. Default policy (.skipExisting) must leave hand-edited file untouched AND never delete source even in .move mode
        var skipConfig = TagTeamConfig()
        #expect(skipConfig.conflictPolicy == .skipExisting)
        skipConfig.fileTransferMode = .move
        let skipSummary = try await sorter.sortAndTag(results: analyzed, in: tempDir, config: skipConfig)
        #expect(skipSummary.sortedPhotoCount == 0)
        #expect(skipSummary.totalFilesWritten == 0)
        #expect(skipSummary.skippedExistingPhotoCount == 1)
        #expect(skipSummary.skippedExistingFileCount == 1)
        #expect(try Data(contentsOf: existingDest) == handEditedSentinel)
        #expect(FileManager.default.fileExists(atPath: srcURL.path))

        // 2. Rename policy (.rename) must preserve original hand-edited file AND write match_01_2.jpg + match_01_2.xmp
        var renameConfig = TagTeamConfig()
        renameConfig.conflictPolicy = .rename
        renameConfig.metadataPolicy = .embedAndXMP
        let renameSummary = try await sorter.sortAndTag(results: analyzed, in: tempDir, config: renameConfig)
        let renamedURL = existingDir.appendingPathComponent("match_01_2.jpg")
        let renamedXMP = existingDir.appendingPathComponent("match_01_2.xmp")
        #expect(renameSummary.sortedPhotoCount == 1)
        #expect(renameSummary.totalFilesWritten == 1)
        #expect(renameSummary.renamedFileCount == 1)
        #expect(try Data(contentsOf: existingDest) == handEditedSentinel)
        #expect(FileManager.default.fileExists(atPath: renamedURL.path))
        #expect(FileManager.default.fileExists(atPath: renamedXMP.path))

        // 3. Explicit Overwrite policy (.overwrite) replaces existing file cleanly
        var overwriteConfig = TagTeamConfig()
        overwriteConfig.conflictPolicy = .overwrite
        let overwriteSummary = try await sorter.sortAndTag(results: analyzed, in: tempDir, config: overwriteConfig)
        #expect(overwriteSummary.sortedPhotoCount == 1)
        #expect(overwriteSummary.totalFilesWritten == 1)
        #expect(try Data(contentsOf: existingDest) != handEditedSentinel)
        #expect(MetadataTagger.readIPTCKeywords(from: existingDest).contains("jersey_7"))
    }

    @Test("BatchSorter.applyFilters and SortBatchSummary separate matched, filtered-out, and truly undetected photos")
    func filterAndSummaryBreakdown() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("TagTeamBreakdownTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let teamURL = tempDir.appendingPathComponent("team.jpg")
        let oppURL = tempDir.appendingPathComponent("opponent.jpg")
        let emptyURL = tempDir.appendingPathComponent("empty.jpg")
        try writeSyntheticJPEG(to: teamURL, width: 160, height: 120)
        try writeSyntheticJPEG(to: oppURL, width: 160, height: 120)
        try writeSyntheticJPEG(to: emptyURL, width: 160, height: 120)

        let teamBlue = JerseyColor(red: 65, green: 97, blue: 122)
        let oppOrange = JerseyColor(red: 224, green: 96, blue: 28)

        let rawResults = [
            PhotoAnalysisResult(
                sourceURL: teamURL, imageWidth: 160, imageHeight: 120, detectedPlayerCount: 1,
                detections: [JerseyDetection(number: "9", confidence: 0.98, jerseyColor: teamBlue, sharpnessScore: 0.8, isPrimarySubject: true)],
                durationSeconds: 0.1
            ),
            PhotoAnalysisResult(
                sourceURL: oppURL, imageWidth: 160, imageHeight: 120, detectedPlayerCount: 1,
                detections: [JerseyDetection(number: "13", confidence: 0.96, jerseyColor: oppOrange, sharpnessScore: 0.8, isPrimarySubject: true)],
                durationSeconds: 0.1
            ),
            PhotoAnalysisResult(
                sourceURL: emptyURL, imageWidth: 160, imageHeight: 120, detectedPlayerCount: 1,
                detections: [],
                durationSeconds: 0.1
            )
        ]

        var cfg = TagTeamConfig()
        cfg.teamJerseyColors = [teamBlue]

        let effective = BatchSorter.applyFilters(to: rawResults, config: cfg)
        #expect(effective[0].uniqueNumbers == ["9"])
        #expect(effective[1].detections.isEmpty)
        #expect(effective[2].detections.isEmpty)

        let sorter = BatchSorter()
        let summary = try await sorter.sortAndTag(
            results: effective,
            in: tempDir,
            config: cfg,
            filteredOutURLs: Set([oppURL])
        )
        #expect(summary.sortedPhotoCount == 1)
        #expect(summary.filteredOutSkippedCount == 1)
        #expect(summary.undetectedSkippedCount == 1)
        #expect(summary.failedCount == 0)

        let sortLog = RunLogger.formatSortSection(summary: summary, config: cfg)
        #expect(sortLog.contains("1 filtered out"))
        #expect(sortLog.contains("FILTERED opponent.jpg"))
        #expect(sortLog.contains("SKIPPED  empty.jpg"))
    }

    @Test("JerseyDetector extracts EXIF DateTimeOriginal with sub-second burst precision")
    func exifCaptureDateParsing() throws {
        let detector = JerseyDetector()

        let props1: [CFString: Any] = [
            kCGImagePropertyExifDictionary: [
                kCGImagePropertyExifDateTimeOriginal: "2026:06:21 14:32:10",
                kCGImagePropertyExifSubsecTimeOriginal: "25"
            ]
        ]
        let props2: [CFString: Any] = [
            kCGImagePropertyExifDictionary: [
                kCGImagePropertyExifDateTimeOriginal: "2026:06:21 14:32:10",
                kCGImagePropertyExifSubsecTimeOriginal: "750"
            ]
        ]
        let tiffFallback: [CFString: Any] = [
            kCGImagePropertyTIFFDictionary: [
                kCGImagePropertyTIFFDateTime: "2026:06:21 14:32:12"
            ]
        ]

        let d1 = try #require(detector.extractCaptureDate(from: props1))
        let d2 = try #require(detector.extractCaptureDate(from: props2))
        let d3 = try #require(detector.extractCaptureDate(from: tiffFallback))

        #expect(abs(d2.timeIntervalSince(d1) - 0.50) < 0.001)
        #expect(abs(d3.timeIntervalSince(d1) - 1.75) < 0.001)
        #expect(detector.extractCaptureDate(from: [:]) == nil)
    }

    @Test("JerseyDetector samples jersey fabric color outside digit ink box and scores sharp subjects above blurry ones")
    func detectorColorSamplingSharpnessAndDeduplication() throws {
        let detector = JerseyDetector()

        // Create a synthetic 200x200 powder-blue jersey (#588BA5) with a heavy black 2-digit block in the center
        let w = 200
        let h = 200
        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        for y in 0..<h {
            for x in 0..<w {
                let i = (y * w + x) * 4
                let inInk = (x >= 72 && x < 128 && y >= 72 && y < 128)
                rgba[i] = inInk ? 8 : 88       // R
                rgba[i + 1] = inInk ? 8 : 139  // G
                rgba[i + 2] = inInk ? 10 : 165 // B
                rgba[i + 3] = 255
            }
        }
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        let syntheticJersey = try #require(CGImage(
            width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
            space: cs, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
            provider: CGDataProvider(data: Data(rgba) as CFData)!, decode: nil,
            shouldInterpolate: false, intent: .defaultIntent
        ))

        let textBox = NormalizedRect(x: 0.36, y: 0.36, width: 0.28, height: 0.28)
        let sampled = try #require(detector.sampleDominantJerseyColor(
            in: syntheticJersey,
            aroundTextBox: textBox,
            fallbackTorso: syntheticJersey
        ))
        let expectedFabric = JerseyColor(red: 88, green: 139, blue: 165)
        // Fabric ring sampling must match the powder blue fabric and NOT be pulled to black by the center ink
        #expect(sampled.gymDistance(to: expectedFabric) < 8.0)

        // Contrast-enhanced pass produces a valid grayscale image of identical dimensions
        let enhanced = try #require(detector.makeContrastEnhancedImage(from: syntheticJersey))
        #expect(enhanced.width == w && enhanced.height == h)

        // Sharpness score: crisp alternating pattern must vastly outrank flat smooth image
        var smooth = [UInt8](repeating: 128, count: 160 * 160 * 4)
        var sharp = [UInt8](repeating: 0, count: 160 * 160 * 4)
        for y in 0..<160 {
            for x in 0..<160 {
                let i = (y * 160 + x) * 4
                let v: UInt8 = ((x / 4 + y / 4) % 2 == 0) ? 240 : 20
                sharp[i] = v; sharp[i + 1] = v; sharp[i + 2] = v; sharp[i + 3] = 255
                smooth[i + 3] = 255
            }
        }
        let smoothCG = try #require(CGImage(
            width: 160, height: 160, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: 160 * 4,
            space: cs, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
            provider: CGDataProvider(data: Data(smooth) as CFData)!, decode: nil,
            shouldInterpolate: false, intent: .defaultIntent
        ))
        let sharpCG = try #require(CGImage(
            width: 160, height: 160, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: 160 * 4,
            space: cs, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
            provider: CGDataProvider(data: Data(sharp) as CFData)!, decode: nil,
            shouldInterpolate: false, intent: .defaultIntent
        ))
        let smoothScore = detector.computeSharpnessScore(of: smoothCG)
        let sharpScore = detector.computeSharpnessScore(of: sharpCG)
        #expect(sharpScore > 0.70)
        #expect(smoothScore < 0.05)

        // Focus-weighted primary ranking: sharp in-focus player beats larger blurry foreground player
        let blurryForeground = JerseyDetection(
            number: "7", confidence: 0.90,
            personBox: NormalizedRect(x: 0.50, y: 0.20, width: 0.40, height: 0.75),
            sharpnessScore: 0.15
        )
        let sharpSubject = JerseyDetection(
            number: "9", confidence: 0.90,
            personBox: NormalizedRect(x: 0.20, y: 0.25, width: 0.22, height: 0.50),
            sharpnessScore: 0.80
        )
        #expect(detector.primaryRankScore(sharpSubject) > detector.primaryRankScore(blurryForeground))

        // Deduplication: overlapping textBox drops lower-confidence duplicate while keeping distinct neighboring player
        let highConf6 = JerseyDetection(
            number: "6", confidence: 0.95,
            personBox: NormalizedRect(x: 0.10, y: 0.20, width: 0.25, height: 0.60),
            torsoBox: NormalizedRect(x: 0.14, y: 0.28, width: 0.17, height: 0.26),
            textBox: NormalizedRect(x: 0.19, y: 0.35, width: 0.06, height: 0.10)
        )
        let dupLowConf5 = JerseyDetection(
            number: "5", confidence: 0.72,
            personBox: NormalizedRect(x: 0.11, y: 0.21, width: 0.24, height: 0.58),
            torsoBox: NormalizedRect(x: 0.15, y: 0.29, width: 0.16, height: 0.25),
            textBox: NormalizedRect(x: 0.195, y: 0.355, width: 0.055, height: 0.095)
        )
        let distinct4 = JerseyDetection(
            number: "4", confidence: 0.92,
            personBox: NormalizedRect(x: 0.60, y: 0.20, width: 0.25, height: 0.60),
            torsoBox: NormalizedRect(x: 0.64, y: 0.28, width: 0.17, height: 0.26),
            textBox: NormalizedRect(x: 0.69, y: 0.35, width: 0.06, height: 0.10)
        )
        let deduped = detector.deduplicateDetections([dupLowConf5, distinct4, highConf6])
        #expect(Set(deduped.map(\.number)) == Set(["6", "4"]))
    }

    @Test("NormalizedRect clamps pixel coordinates safely and computes IoU accurately")
    func normalizedRectGeometry() {
        let a = NormalizedRect(x: 0.2, y: 0.2, width: 0.4, height: 0.4)
        let b = NormalizedRect(x: 0.4, y: 0.2, width: 0.4, height: 0.4)
        // Intersection = 0.2 * 0.4 = 0.08, Union = 0.16 + 0.16 - 0.08 = 0.24 -> IoU = 1/3
        #expect(abs(a.iou(with: b) - (1.0 / 3.0)) < 0.0001)

        let outOfBounds = NormalizedRect(x: -0.2, y: 0.8, width: 0.5, height: 0.5)
        let px = outOfBounds.toPixelRect(imageWidth: 1000, imageHeight: 1000)
        #expect(px.origin.x == 0)
        #expect(px.maxY <= 1000)
    }

    // MARK: - Helper

    private func writeSyntheticJPEG(
        to url: URL,
        width: Int,
        height: Int,
        existingKeywords: [String] = [],
        cameraModel: String? = nil
    ) throws {
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        let bytes = Data(repeating: 140, count: width * height * 4)
        let cg = CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: cs,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
            provider: CGDataProvider(data: bytes as CFData)!,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )!

        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw TagTeamError.metadataWriteFailed(url, "Could not create test JPEG")
        }

        var props: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: 0.92
        ]
        if !existingKeywords.isEmpty {
            props[kCGImagePropertyIPTCDictionary] = [
                kCGImagePropertyIPTCKeywords: existingKeywords
            ]
        }
        if let cameraModel {
            props[kCGImagePropertyTIFFDictionary] = [
                kCGImagePropertyTIFFModel: cameraModel
            ]
        }
        CGImageDestinationAddImage(dest, cg, props as CFDictionary)
        #expect(CGImageDestinationFinalize(dest))
    }
}
