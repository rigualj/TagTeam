import CoreGraphics
import Foundation

/// Normalized rectangle (`0.0 ... 1.0`) in top-left origin image coordinates (`x: left→right`, `y: top→bottom`)
/// so SwiftUI overlays, tests, and serialization share one consistent coordinate system.
public struct NormalizedRect: Sendable, Codable, Equatable, Hashable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = min(max(x, 0.0), 1.0)
        self.y = min(max(y, 0.0), 1.0)
        self.width = min(max(width, 0.0), 1.0 - self.x)
        self.height = min(max(height, 0.0), 1.0 - self.y)
    }

    /// Converts a Vision bottom-left normalized bounding box into top-left normalized coordinates.
    public static func fromVision(_ visionRect: CGRect) -> NormalizedRect {
        NormalizedRect(
            x: Double(visionRect.origin.x),
            y: Double(1.0 - visionRect.origin.y - visionRect.size.height),
            width: Double(visionRect.size.width),
            height: Double(visionRect.size.height)
        )
    }

    public var area: Double { width * height }
    public var centerX: Double { x + width * 0.5 }
    public var centerY: Double { y + height * 0.5 }

    public func toPixelRect(imageWidth: Int, imageHeight: Int) -> CGRect {
        let w = CGFloat(imageWidth)
        let h = CGFloat(imageHeight)
        return CGRect(
            x: (CGFloat(x) * w).rounded(.down),
            y: (CGFloat(y) * h).rounded(.down),
            width: max(1, (CGFloat(width) * w).rounded(.up)),
            height: max(1, (CGFloat(height) * h).rounded(.up))
        )
    }

    /// Intersection-over-Union (`0.0 ... 1.0`) for deduplicating overlapping player detections.
    public func iou(with other: NormalizedRect) -> Double {
        let interLeft = max(x, other.x)
        let interTop = max(y, other.y)
        let interRight = min(x + width, other.x + other.width)
        let interBottom = min(y + height, other.y + other.height)
        let interW = max(0.0, interRight - interLeft)
        let interH = max(0.0, interBottom - interTop)
        let interArea = interW * interH
        let unionArea = area + other.area - interArea
        guard unionArea > 1e-9 else { return 0.0 }
        return interArea / unionArea
    }
}

/// How a jersey number detection was obtained.
public enum DetectionSource: String, Sendable, Codable, Equatable, Hashable {
    case poseTorsoOCR = "pose-torso"
    case upperBodyOCR = "upper-body"
    case anchoredDigitBlob = "digit-blob"
    case enhancedTorsoOCR = "enhanced-torso"
    case burstPropagated = "burst-sync"
    case manual = "manual"

    public var displayName: String {
        switch self {
        case .poseTorsoOCR: return "Body Pose + Torso OCR"
        case .upperBodyOCR: return "Upper-Body OCR"
        case .anchoredDigitBlob: return "Isolated Digit Blob OCR"
        case .enhancedTorsoOCR: return "Enhanced Contrast OCR"
        case .burstPropagated: return "Burst Sequence Sync"
        case .manual: return "Manual Tag"
        }
    }
}

/// Dominant sRGB jersey fabric color sampled from a player's torso, with gym-lighting-aware CIE Lab distance.
public struct JerseyColor: Sendable, Codable, Equatable, Hashable {
    public var red: UInt8
    public var green: UInt8
    public var blue: UInt8

    public init(red: UInt8, green: UInt8, blue: UInt8) {
        self.red = red
        self.green = green
        self.blue = blue
    }

    public var hexString: String {
        String(format: "#%02X%02X%02X", red, green, blue)
    }

    public init?(parsing raw: String) {
        let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "#"))
            .lowercased()
        switch cleaned {
        case "white": self.init(red: 245, green: 245, blue: 245); return
        case "black": self.init(red: 22, green: 22, blue: 26); return
        case "navy": self.init(red: 25, green: 42, blue: 86); return
        case "blue", "royal": self.init(red: 36, green: 102, blue: 205); return
        case "lightblue", "sky", "powder": self.init(red: 132, green: 188, blue: 220); return
        case "red": self.init(red: 200, green: 36, blue: 42); return
        case "maroon": self.init(red: 112, green: 34, blue: 44); return
        case "purple": self.init(red: 82, green: 46, blue: 122); return
        case "pink": self.init(red: 230, green: 105, blue: 158); return
        case "green": self.init(red: 34, green: 132, blue: 72); return
        case "yellow", "gold": self.init(red: 235, green: 196, blue: 46); return
        case "orange": self.init(red: 232, green: 112, blue: 32); return
        default: break
        }
        guard cleaned.count == 6, let val = UInt32(cleaned, radix: 16) else { return nil }
        self.init(
            red: UInt8((val >> 16) & 0xFF),
            green: UInt8((val >> 8) & 0xFF),
            blue: UInt8(val & 0xFF)
        )
    }

    /// Converts sRGB (0...255) to perceptual CIE L*a*b* (D65).
    public func toLab() -> (l: Double, a: Double, b: Double) {
        func linearize(_ c: UInt8) -> Double {
            let v = Double(c) / 255.0
            return v <= 0.04045 ? (v / 12.92) : pow((v + 0.055) / 1.055, 2.4)
        }
        let r = linearize(red)
        let g = linearize(green)
        let b = linearize(blue)

        let x = (r * 0.4124564 + g * 0.3575761 + b * 0.1804375) / 0.95047
        let y = (r * 0.2126729 + g * 0.7151522 + b * 0.0721750) / 1.00000
        let z = (r * 0.0193339 + g * 0.1191920 + b * 0.9503041) / 1.08883

        func f(_ t: Double) -> Double {
            t > 0.008856 ? cbrt(t) : (7.787 * t + 16.0 / 116.0)
        }
        let fx = f(x), fy = f(y), fz = f(z)
        return (116.0 * fy - 16.0, 500.0 * (fx - fy), 200.0 * (fy - fz))
    }

    /// Indoor-gym-aware perceptual color distance.
    /// Tolerates lighting/shadow brightness shifts on chromatic jerseys while strictly separating
    /// different hues (e.g. powder blue vs maroon/purple/pink) and white vs black liberos.
    public func gymDistance(to other: JerseyColor) -> Double {
        let c1 = toLab()
        let c2 = other.toLab()
        let chroma1 = hypot(c1.a, c1.b)
        let chroma2 = hypot(c2.a, c2.b)

        // When both colors have real saturation (not white/gray/black), down-weight lightness shifts from gym shadows
        // and emphasize chromaticity (a*, b*) so blue jerseys cleanly separate from shadowed white/beige opponents!
        let bothChromatic = (chroma1 >= 12.0 && chroma2 >= 12.0)
        let eitherChromatic = (chroma1 >= 12.0 || chroma2 >= 12.0)
        let lWeight = bothChromatic ? 0.50 : 0.92
        let abWeight = eitherChromatic ? 1.35 : 1.0

        let dl = (c1.l - c2.l) * lWeight
        let da = (c1.a - c2.a) * abWeight
        let db = (c1.b - c2.b) * abWeight
        return sqrt(dl * dl + da * da + db * db)
    }

    public func matches(anyOf targets: [JerseyColor], tolerance: Double) -> Bool {
        guard !targets.isEmpty else { return true }
        return targets.contains { gymDistance(to: $0) <= tolerance }
    }
}

/// A single detected jersey number on a player inside a photo.
public struct JerseyDetection: Sendable, Codable, Equatable, Hashable, Identifiable {
    public let id: UUID
    /// Normalized jersey number string (e.g. `"2"`, `"12"`, `"0"`, `"00"`).
    public var number: String
    /// Combined detection/OCR confidence (`0.0 ... 1.0`).
    public var confidence: Double
    /// Full player bounding box in top-left normalized coordinates (nil for manual tags).
    public var personBox: NormalizedRect?
    /// Isolated chest/back jersey crop box in top-left normalized coordinates.
    public var torsoBox: NormalizedRect?
    /// Exact recognized digit box in top-left normalized coordinates.
    public var textBox: NormalizedRect?
    /// Dominant jersey fabric color sampled from the player's torso (used for instant Team/Libero color filtering).
    public var jerseyColor: JerseyColor?
    /// Relative focus/edge-sharpness score of the torso crop (`0.0 ... 1.0+`).
    public var sharpnessScore: Double
    /// True for the largest/sharpest subject in the photo.
    public var isPrimarySubject: Bool
    public var source: DetectionSource

    public init(
        id: UUID = UUID(),
        number: String,
        confidence: Double,
        personBox: NormalizedRect? = nil,
        torsoBox: NormalizedRect? = nil,
        textBox: NormalizedRect? = nil,
        jerseyColor: JerseyColor? = nil,
        sharpnessScore: Double = 0.0,
        isPrimarySubject: Bool = false,
        source: DetectionSource = .poseTorsoOCR
    ) {
        self.id = id
        self.number = number
        self.confidence = min(max(confidence, 0.0), 1.0)
        self.personBox = personBox
        self.torsoBox = torsoBox
        self.textBox = textBox
        self.jerseyColor = jerseyColor
        self.sharpnessScore = max(0.0, sharpnessScore)
        self.isPrimarySubject = isPrimarySubject
        self.source = source
    }

    /// Focus-weighted primary-subject score prioritizing optical sharpness over raw box size
    /// so in-focus action subjects beat large blurry foreground passers-by.
    public var primarySubjectRankScore: Double {
        let boxArea = personBox?.area ?? torsoBox?.area ?? 0.01
        let areaScore = min(1.0, sqrt(boxArea) * 2.2)
        return sharpnessScore * 0.55 + areaScore * 0.30 + confidence * 0.15
    }

    /// Marks the highest-scoring detection as `isPrimarySubject` and sorts primary-first, then numerically.
    public static func markPrimaryAndSort(_ detections: inout [JerseyDetection]) {
        for idx in detections.indices {
            detections[idx].isPrimarySubject = false
        }
        if let bestIdx = detections.indices.max(by: {
            detections[$0].primarySubjectRankScore < detections[$1].primarySubjectRankScore
        }) {
            detections[bestIdx].isPrimarySubject = true
        }
        detections.sort { lhs, rhs in
            if lhs.isPrimarySubject != rhs.isPrimarySubject {
                return lhs.isPrimarySubject
            }
            return JerseyNumberParser.compareNumbers(lhs.number, rhs.number)
        }
    }
}

/// A detected player torso in a photo whose jersey number wasn't read directly by OCR on this frame
/// (retained so Burst Sequence Sync can propagate confirmed numbers from adjacent burst frames).
public struct UnidentifiedPlayer: Sendable, Codable, Equatable, Hashable {
    public var personBox: NormalizedRect
    public var torsoBox: NormalizedRect
    public var jerseyColor: JerseyColor?
    public var sharpnessScore: Double

    public init(
        personBox: NormalizedRect,
        torsoBox: NormalizedRect,
        jerseyColor: JerseyColor? = nil,
        sharpnessScore: Double = 0.0
    ) {
        self.personBox = personBox
        self.torsoBox = torsoBox
        self.jerseyColor = jerseyColor
        self.sharpnessScore = max(0.0, sharpnessScore)
    }
}

/// Analysis result for one photo in a sports shoot.
public struct PhotoAnalysisResult: Sendable, Codable, Equatable, Identifiable {
    public var id: URL { sourceURL }
    public let sourceURL: URL
    public let imageWidth: Int
    public let imageHeight: Int
    /// EXIF `DateTimeOriginal` (with sub-second precision when present) for deterministic burst grouping.
    public let captureDate: Date?
    public let detectedPlayerCount: Int
    public var detections: [JerseyDetection]
    /// Detected players on this frame without an OCR read yet (used by Burst Sequence Sync).
    public var unidentifiedPlayers: [UnidentifiedPlayer]
    public let durationSeconds: Double
    public let errorDescription: String?

    public init(
        sourceURL: URL,
        imageWidth: Int,
        imageHeight: Int,
        captureDate: Date? = nil,
        detectedPlayerCount: Int,
        detections: [JerseyDetection],
        unidentifiedPlayers: [UnidentifiedPlayer] = [],
        durationSeconds: Double,
        errorDescription: String? = nil
    ) {
        self.sourceURL = sourceURL
        self.imageWidth = imageWidth
        self.imageHeight = imageHeight
        self.captureDate = captureDate
        self.detectedPlayerCount = detectedPlayerCount
        self.detections = detections
        self.unidentifiedPlayers = unidentifiedPlayers
        self.durationSeconds = durationSeconds
        self.errorDescription = errorDescription
    }

    /// Unique jersey numbers detected in this photo, sorted naturally (0, 00, 1, 2, ..., 12, ...).
    public var uniqueNumbers: [String] {
        let set = Set(detections.map(\.number))
        return set.sorted(by: JerseyNumberParser.compareNumbers)
    }

    public var hasDetections: Bool {
        !detections.isEmpty
    }

    public var highestConfidence: Double {
        detections.map(\.confidence).max() ?? 0.0
    }

    public var primaryNumber: String? {
        detections.first(where: \.isPrimarySubject)?.number ?? detections.max(by: { $0.confidence < $1.confidence })?.number
    }
}

/// Whether matched photos are copied (using APFS copy-on-write cloning) or moved into jersey subfolders.
public enum FileTransferMode: String, Sendable, Codable, CaseIterable, Identifiable, Hashable {
    case copyClone = "copy"
    case move = "move"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .copyClone: return "Copy / APFS Clone (Safe)"
        case .move: return "Move Matched Files"
        }
    }

    public static func parse(_ raw: String) -> FileTransferMode? {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "copy", "clone", "safe": return .copyClone
        case "move", "mv": return .move
        default: return nil
        }
    }
}

/// How multi-player sports shots (e.g. #12 spiking + #4 blocking) are routed to folders.
public enum MultiPlayerPolicy: String, Sendable, Codable, CaseIterable, Identifiable, Hashable {
    case allDetectedPlayers = "all"
    case primarySubjectOnly = "primary"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .allDetectedPlayers: return "Every Detected Player"
        case .primarySubjectOnly: return "Primary Subject Only"
        }
    }

    public static func parse(_ raw: String) -> MultiPlayerPolicy? {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "all", "multi", "every": return .allDetectedPlayers
        case "primary", "main", "single", "sharpest": return .primarySubjectOnly
        default: return nil
        }
    }
}

/// What to do when a sorted destination file already exists inside a `jersey_XX/` subfolder.
public enum FileConflictPolicy: String, Sendable, Codable, CaseIterable, Identifiable, Hashable {
    /// Never overwrite existing files in destination jersey folders (safe default).
    case skipExisting = "skip"
    /// Keep existing files untouched and save a numbered copy (`IMG_001_2.jpg`, `_3`, ...).
    case rename = "rename"
    /// Explicitly replace existing files in destination jersey folders.
    case overwrite = "overwrite"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .skipExisting: return "Skip Existing (Safe Default)"
        case .rename: return "Keep Both (Rename _2, _3)"
        case .overwrite: return "Overwrite Existing"
        }
    }

    public static func parse(_ raw: String) -> FileConflictPolicy? {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "skip", "safe", "keep-existing": return .skipExisting
        case "rename", "keep-both", "number", "suffix": return .rename
        case "overwrite", "replace", "force": return .overwrite
        default: return nil
        }
    }
}

/// How detected jersey tags are written into image metadata.
public enum MetadataTagPolicy: String, Sendable, Codable, CaseIterable, Identifiable, Hashable {
    /// Losslessly injects IPTC Keywords (`jersey_12`, `#12`) + EXIF UserComment into sorted JPEGs without re-encoding pixels.
    case embedLosslessIPTCAndEXIF = "iptc"
    /// Writes standards-compliant `.xmp` sidecar files alongside sorted images (also ideal for future Sony `.ARW` RAW workflows).
    case xmpSidecarOnly = "xmp"
    /// Writes both lossless embedded IPTC/EXIF (for JPEGs) and `.xmp` sidecar.
    case embedAndXMP = "both"
    /// Leaves image metadata untouched.
    case none = "none"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .embedLosslessIPTCAndEXIF: return "Lossless IPTC / EXIF Keywords"
        case .xmpSidecarOnly: return "XMP Sidecar Only (RAW-Ready)"
        case .embedAndXMP: return "Both Lossless IPTC + XMP Sidecar"
        case .none: return "None (Folders Only)"
        }
    }

    public static func parse(_ raw: String) -> MetadataTagPolicy? {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "iptc", "exif", "embed", "embedded": return .embedLosslessIPTCAndEXIF
        case "xmp", "sidecar": return .xmpSidecarOnly
        case "both", "all": return .embedAndXMP
        case "none", "off": return MetadataTagPolicy.none
        default: return nil
        }
    }
}

/// Complete configuration for analyzing and sorting a sports photo folder.
public struct TagTeamConfig: Sendable, Codable, Equatable {
    /// Subfolder prefix inside the source directory (default `"jersey_"` -> `jersey_12/`).
    public var folderPrefix: String
    /// Minimum combined confidence (`0.15 ... 0.95`) required to accept an automatic jersey detection.
    public var minConfidence: Double
    /// Minimum normalized player height (`0.04 ... 0.40`) to ignore distant spectators and far-court players.
    public var minPlayerHeightFraction: Double
    /// Optional minimum torso focus sharpness (`0.0 ... 0.60`, default `0.0` = keep all). Increase to ignore blurry out-of-focus foreground/background players.
    public var minSharpness: Double
    /// Optional roster whitelist (e.g. `["2", "4", "7", "12", "15"]`). When empty, accepts any valid jersey number (`0`, `00`, `1...99`).
    public var rosterFilter: Set<String>
    /// Optional team jersey colors to keep (e.g. primary team color + optional Libero contrasting color). Empty = allow all jersey colors.
    public var teamJerseyColors: [JerseyColor]
    /// Perceptual CIE Lab gym distance threshold (`12 ... 50`, default `28` Balanced).
    public var jerseyColorTolerance: Double
    public var multiPlayerPolicy: MultiPlayerPolicy
    public var fileTransferMode: FileTransferMode
    public var metadataPolicy: MetadataTagPolicy
    /// Include PNG, HEIC, and TIFF in addition to JPEG.
    public var includeAllImageFormats: Bool
    /// How to handle files that already exist in a destination `jersey_XX/` subfolder (defaults to `.skipExisting` so hand-edited copies are never quietly overwritten).
    public var conflictPolicy: FileConflictPolicy
    /// Backwards-compatible convenience accessor mirroring `conflictPolicy == .skipExisting`.
    public var skipExisting: Bool {
        get { conflictPolicy == .skipExisting }
        set { conflictPolicy = newValue ? .skipExisting : .overwrite }
    }
    /// When true, runs a second deterministic contrast-boosted OCR pass if the first torso pass finds nothing (helps through volleyball nets).
    public var enableEnhancedSecondPass: Bool
    /// When true (default), uses hardware-accelerated 3200px JPEG decoding during analysis (3x-4x faster & much lower RAM on 26-61MP files; Sort & Tag still uses full-res originals).
    public var fastDecodeEnabled: Bool
    /// When true (default), propagates confirmed jersey detections across consecutive burst frames shot within `burstWindowSeconds` when player boxes overlap and jersey colors match.
    public var burstSyncEnabled: Bool
    /// Max gap in seconds between adjacent frames in a burst sequence (default `1.8s`).
    public var burstWindowSeconds: Double

    public init(
        folderPrefix: String = "jersey_",
        minConfidence: Double = 0.42,
        minPlayerHeightFraction: Double = 0.09,
        minSharpness: Double = 0.0,
        rosterFilter: Set<String> = [],
        teamJerseyColors: [JerseyColor] = [],
        jerseyColorTolerance: Double = 28.0,
        multiPlayerPolicy: MultiPlayerPolicy = .allDetectedPlayers,
        fileTransferMode: FileTransferMode = .copyClone,
        metadataPolicy: MetadataTagPolicy = .embedLosslessIPTCAndEXIF,
        includeAllImageFormats: Bool = false,
        conflictPolicy: FileConflictPolicy = .skipExisting,
        enableEnhancedSecondPass: Bool = true,
        fastDecodeEnabled: Bool = true,
        burstSyncEnabled: Bool = true,
        burstWindowSeconds: Double = 1.8
    ) {
        self.folderPrefix = folderPrefix
        self.minConfidence = min(max(minConfidence, 0.15), 0.95)
        self.minPlayerHeightFraction = min(max(minPlayerHeightFraction, 0.04), 0.40)
        self.minSharpness = min(max(minSharpness, 0.0), 0.60)
        self.rosterFilter = rosterFilter
        self.teamJerseyColors = teamJerseyColors
        self.jerseyColorTolerance = min(max(jerseyColorTolerance, 12.0), 50.0)
        self.multiPlayerPolicy = multiPlayerPolicy
        self.fileTransferMode = fileTransferMode
        self.metadataPolicy = metadataPolicy
        self.includeAllImageFormats = includeAllImageFormats
        self.conflictPolicy = conflictPolicy
        self.enableEnhancedSecondPass = enableEnhancedSecondPass
        self.fastDecodeEnabled = fastDecodeEnabled
        self.burstSyncEnabled = burstSyncEnabled
        self.burstWindowSeconds = min(max(burstWindowSeconds, 0.3), 5.0)
    }

    public var sanitizedFolderPrefix: String {
        let trimmed = folderPrefix
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: ":", with: "_")
        return trimmed.isEmpty ? "jersey_" : trimmed
    }

    public func subfolderName(for number: String) -> String {
        "\(sanitizedFolderPrefix)\(number)"
    }
}

/// Progress update emitted during folder analysis.
public struct AnalysisProgress: Sendable {
    public let completed: Int
    public let total: Int
    public let currentFileName: String
    public let latestResult: PhotoAnalysisResult
}

/// Progress update emitted during folder sorting & metadata tagging.
public struct SortProgress: Sendable {
    public let completed: Int
    public let total: Int
    public let currentFileName: String
}

/// Result of sorting a single photo into one or more jersey subfolders.
public struct PhotoSortOutcome: Sendable, Equatable {
    public let sourceURL: URL
    public let assignedNumbers: [String]
    public let destinationURLs: [URL]
    public let skippedUndetected: Bool
    public let filteredOut: Bool
    public let skippedExisting: Bool
    public let skippedExistingCount: Int
    public let renamedCount: Int
    public let metadataTagged: Bool
    public let errorDescription: String?

    public init(
        sourceURL: URL,
        assignedNumbers: [String],
        destinationURLs: [URL],
        skippedUndetected: Bool,
        filteredOut: Bool = false,
        skippedExisting: Bool,
        skippedExistingCount: Int = 0,
        renamedCount: Int = 0,
        metadataTagged: Bool,
        errorDescription: String?
    ) {
        self.sourceURL = sourceURL
        self.assignedNumbers = assignedNumbers
        self.destinationURLs = destinationURLs
        self.skippedUndetected = skippedUndetected
        self.filteredOut = filteredOut
        self.skippedExisting = skippedExisting
        self.skippedExistingCount = skippedExistingCount
        self.renamedCount = renamedCount
        self.metadataTagged = metadataTagged
        self.errorDescription = errorDescription
    }
}

/// Summary of a complete Sort & Tag batch run.
public struct SortBatchSummary: Sendable, Equatable {
    public let inputFolder: URL
    public let outcomes: [PhotoSortOutcome]
    public let createdFolders: [URL]
    public let totalDurationSeconds: Double

    public var sortedPhotoCount: Int {
        outcomes.filter { !$0.skippedUndetected && !$0.filteredOut && !$0.skippedExisting && $0.errorDescription == nil }.count
    }

    public var totalFilesWritten: Int {
        outcomes.reduce(0) { $0 + ($1.skippedExisting ? 0 : $1.destinationURLs.count) }
    }

    public var filteredOutSkippedCount: Int {
        outcomes.filter(\.filteredOut).count
    }

    public var undetectedSkippedCount: Int {
        outcomes.filter { $0.skippedUndetected && !$0.filteredOut }.count
    }

    public var skippedExistingPhotoCount: Int {
        outcomes.filter { $0.skippedExisting || $0.skippedExistingCount > 0 }.count
    }

    public var skippedExistingFileCount: Int {
        outcomes.reduce(0) { $0 + $1.skippedExistingCount }
    }

    public var renamedFileCount: Int {
        outcomes.reduce(0) { $0 + $1.renamedCount }
    }

    public var failedCount: Int {
        outcomes.filter { $0.errorDescription != nil }.count
    }
}

/// Domain errors thrown by TagTeamCore.
public enum TagTeamError: LocalizedError, Sendable {
    case inputFolderNotFound(URL)
    case noMatchingImagesFound(URL)
    case unreadableImage(URL)
    case metadataWriteFailed(URL, String)
    case visionAnalysisFailed(String)

    public var errorDescription: String? {
        switch self {
        case .inputFolderNotFound(let url):
            return "Folder not found: \(url.path)"
        case .noMatchingImagesFound(let url):
            return "No matching image files found in \(url.lastPathComponent)."
        case .unreadableImage(let url):
            return "Could not decode image: \(url.lastPathComponent)"
        case let .metadataWriteFailed(url, reason):
            return "Could not write metadata to \(url.lastPathComponent): \(reason)"
        case .visionAnalysisFailed(let reason):
            return "Vision analysis failed: \(reason)"
        }
    }
}

/// Strict, deterministic parser & normalizer for sports jersey numbers (`0`, `00`, `1...99`)
/// and comma/space-separated team rosters.
public enum JerseyNumberParser {
    /// Parses a user-entered team roster string like `"2, 4, 7, 12 15 #22"` into normalized numbers.
    public static func parseRoster(_ raw: String) -> Set<String> {
        let separators = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ",;|/#"))
        let tokens = raw.components(separatedBy: separators)
        var result: Set<String> = []
        for token in tokens where !token.isEmpty {
            if let normalized = normalizeStrictDigits(token) {
                result.insert(normalized)
            }
        }
        return result
    }

    /// Strictly normalizes a purely numeric jersey token (`"0"`, `"00"`, `"1"..."99"`).
    public static func normalizeStrictDigits(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 2 else { return nil }
        guard trimmed.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        if trimmed == "00" { return "00" }
        if trimmed == "0" { return "0" }
        guard let value = Int(trimmed), value >= 1, value <= 99 else { return nil }
        return String(value)
    }

    /// Parses an OCR candidate string from a player's torso crop.
    /// Returns `(normalizedNumber, confidenceMultiplier)` or `nil` if the token is not a valid jersey number.
    public static func extractFromOCRCandidate(_ raw: String) -> (number: String, qualityFactor: Double)? {
        let trimmed = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "#.,:-_|()[]"))
        guard !trimmed.isEmpty else { return nil }

        // Reject multi-word text (e.g. "COURT 4", "CLUB VOLLEYBALL", "2026 TOURNAMENT")
        // unless it's strictly a single short numeric token or a tiny 2-digit number split by a space ("1 2" on wide jersey kerning)
        let parts = trimmed.split(whereSeparator: \.isWhitespace).map(String.init)
        if parts.count > 2 {
            return nil
        }

        let compact: String
        let spacingPenalty: Double
        if parts.count == 2 {
            // Allow single-digit + single-digit with wide jersey kerning (e.g. "1 2" -> "12")
            guard parts[0].count == 1, parts[1].count == 1 else { return nil }
            compact = parts[0] + parts[1]
            spacingPenalty = 0.88
        } else {
            compact = parts[0]
            spacingPenalty = 1.0
        }

        guard compact.count >= 1, compact.count <= 2 else { return nil }

        // Fast path: pure ASCII digits (highest confidence)
        if let strict = normalizeStrictDigits(compact) {
            return (strict, 1.0 * spacingPenalty)
        }

        // Careful OCR lookalike rescue ONLY for 2-character tokens that already contain at least one real digit
        // (e.g. "1O" -> "10", "l2" -> "12", "2I" -> "21", "S4" -> nil — avoids turning letters like "GO"/"IN" into numbers!)
        guard compact.count == 2 else { return nil }
        let hasRealDigit = compact.contains { $0.isASCII && $0.isNumber }
        guard hasRealDigit else { return nil }

        var mapped = ""
        for ch in compact {
            if ch.isASCII && ch.isNumber {
                mapped.append(ch)
            } else {
                switch ch {
                case "O", "o", "D", "Q": mapped.append("0")
                case "I", "i", "l", "|": mapped.append("1")
                case "Z", "z": mapped.append("2")
                case "S", "s": mapped.append("5")
                case "B": mapped.append("8")
                default: return nil
                }
            }
        }
        guard let rescued = normalizeStrictDigits(mapped) else { return nil }
        return (rescued, 0.84 * spacingPenalty)
    }

    /// Natural numeric sort order for jersey numbers: `0`, `00`, `1`, `2`, ..., `10`, `12`, ..., `99`.
    public static func compareNumbers(_ lhs: String, _ rhs: String) -> Bool {
        if lhs == rhs { return false }
        let lVal = Int(lhs) ?? Int.max
        let rVal = Int(rhs) ?? Int.max
        if lVal != rVal {
            return lVal < rVal
        }
        return lhs.count < rhs.count
    }
}
