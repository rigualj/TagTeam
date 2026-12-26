import CoreGraphics
import Foundation
import ImageIO
import TagTeamCore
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
