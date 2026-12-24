import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Writes detected jersey numbers into image metadata without re-compressing JPEG pixels
/// (`CGImageDestinationCopyImageSource` + `CGMutableImageMetadata`), and optionally generates
/// standards-compliant Adobe `.xmp` sidecars (compatible with Lightroom Classic, Photo Mechanic,
/// Apple Photos, and future Sony `.ARW` RAW pre-import workflows).
public enum MetadataTagger {
    /// Builds standardized keywords for a list of detected jersey numbers (e.g. `["jersey_2", "#2", "jersey_12", "#12"]`).
    public static func keywords(for numbers: [String], prefix: String = "jersey_") -> [String] {
        var result: [String] = []
        let cleanPrefix = prefix.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectivePrefix = cleanPrefix.isEmpty ? "jersey_" : cleanPrefix
        for num in numbers {
            let folderTag = "\(effectivePrefix)\(num)"
            let hashTag = "#\(num)"
            if !result.contains(folderTag) { result.append(folderTag) }
            if !result.contains(hashTag) { result.append(hashTag) }
        }
        return result
    }

    /// Copies `sourceURL` to `destinationURL` while losslessly injecting XMP/IPTC Keywords (`dc:subject`)
    /// & EXIF `UserComment` with ZERO JPEG pixel re-encoding. Preserves all original camera EXIF, lens,
    /// copyright, GPS, existing keywords, and ICC profile.
    public static func copyLosslesslyWithJerseyMetadata(
        from sourceURL: URL,
        to destinationURL: URL,
        numbers: [String],
        prefix: String = "jersey_"
    ) throws {
        guard !numbers.isEmpty else {
            try? FileManager.default.removeItem(at: destinationURL)
            try FileManager.default.copyItem(at: sourceURL, to: destinationURL)
            return
        }

        guard let source = CGImageSourceCreateWithURL(sourceURL as CFURL, nil),
              let sourceType = CGImageSourceGetType(source) else {
            throw TagTeamError.metadataWriteFailed(sourceURL, "Could not open image source.")
        }

        let mutableMetadata: CGMutableImageMetadata
        if let existingMeta = CGImageSourceCopyMetadataAtIndex(source, 0, nil),
           let copy = CGImageMetadataCreateMutableCopy(existingMeta) {
            mutableMetadata = copy
        } else {
            mutableMetadata = CGImageMetadataCreateMutable()
        }

        // Gather existing keywords from both IPTC dictionary and XMP dc:subject so we merge cleanly
        var mergedKeywords = readKeywords(fromSource: source)
        let newKeywords = keywords(for: numbers, prefix: prefix)
        for kw in newKeywords where !mergedKeywords.contains(kw) {
            mergedKeywords.append(kw)
        }

        // Set standards-compliant Dublin Core `dc:subject` (un-ordered bag of keywords) —
        // ImageIO mirrors this seamlessly to IPTC Keywords & Lightroom/Photo Mechanic/Apple Photos keywords.
        if let subjectTag = CGImageMetadataTagCreate(
            kCGImageMetadataNamespaceDublinCore,
            kCGImageMetadataPrefixDublinCore,
            "subject" as CFString,
            .arrayUnordered,
            mergedKeywords as CFArray
        ) {
            CGImageMetadataSetTagWithPath(mutableMetadata, nil, "dc:subject" as CFString, subjectTag)
        }

        // Also record a clean summary in EXIF UserComment
        let existingProps = (CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]) ?? [:]
        let existingEXIF = (existingProps[kCGImagePropertyExifDictionary] as? [CFString: Any]) ?? [:]
        let summaryTag = "TagTeam: " + numbers.map { "#\($0)" }.joined(separator: ", ")
        let finalComment: String
        if let existingComment = existingEXIF[kCGImagePropertyExifUserComment] as? String,
           !existingComment.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            finalComment = existingComment.contains(summaryTag) ? existingComment : "\(existingComment) | \(summaryTag)"
        } else {
            finalComment = summaryTag
        }
        CGImageMetadataSetValueWithPath(
            mutableMetadata,
            nil,
            "exif:UserComment" as CFString,
            finalComment as CFString
        )

        let tempURL = destinationURL
            .deletingLastPathComponent()
            .appendingPathComponent(".tagteam-tmp-\(UUID().uuidString).\(destinationURL.pathExtension)")
        defer { try? FileManager.default.removeItem(at: tempURL) }

        guard let destination = CGImageDestinationCreateWithURL(tempURL as CFURL, sourceType, 1, nil) else {
            throw TagTeamError.metadataWriteFailed(destinationURL, "Could not create image destination.")
        }

        let copyOptions: [CFString: Any] = [
            kCGImageDestinationMetadata: mutableMetadata,
            kCGImageDestinationMergeMetadata: true
        ]

        var cfError: Unmanaged<CFError>?
        let success = CGImageDestinationCopyImageSource(
            destination,
            source,
            copyOptions as CFDictionary,
            &cfError
        )

        if !success {
            let reason = cfError?.takeRetainedValue().localizedDescription ?? "CGImageDestinationCopyImageSource failed"
            throw TagTeamError.metadataWriteFailed(destinationURL, reason)
        }

        try? FileManager.default.removeItem(at: destinationURL)
        try FileManager.default.moveItem(at: tempURL, to: destinationURL)
    }

    /// Writes a standards-compliant Adobe `.xmp` sidecar next to `imageURL` containing `<dc:subject>` keywords
    /// (`jersey_12`, `#12`, etc.) so Lightroom Classic and Photo Mechanic import jersey tags cleanly.
    @discardableResult
    public static func writeXMPSidecar(
        for imageURL: URL,
        numbers: [String],
        prefix: String = "jersey_"
    ) throws -> URL {
        let sidecarURL = imageURL.deletingPathExtension().appendingPathExtension("xmp")
        let tags = keywords(for: numbers, prefix: prefix)

        let escapedItems = tags.map { tag -> String in
            let escaped = tag
                .replacingOccurrences(of: "&", with: "&amp;")
                .replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: ">", with: "&gt;")
            return "          <rdf:li>\(escaped)</rdf:li>"
        }.joined(separator: "\n")

        let xmpXML = """
        <?xpacket begin="\u{FEFF}" id="W5M0MpCehiHzreSzNTczkc9d"?>
        <x:xmpmeta xmlns:x="adobe:ns:meta/" x:xmptk="TagTeam">
          <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
            <rdf:Description rdf:about=""
                xmlns:dc="http://purl.org/dc/elements/1.1/"
                xmlns:lr="http://ns.adobe.com/lightroom/1.0/">
              <dc:subject>
                <rdf:Bag>
        \(escapedItems)
                </rdf:Bag>
              </dc:subject>
              <lr:hierarchicalSubject>
                <rdf:Bag>
        \(escapedItems)
                </rdf:Bag>
              </lr:hierarchicalSubject>
            </rdf:Description>
          </rdf:RDF>
        </x:xmpmeta>
        <?xpacket end="w"?>
        """

        try xmpXML.write(to: sidecarURL, atomically: true, encoding: .utf8)
        return sidecarURL
    }

    /// Reads IPTC/XMP keywords back from an image file (useful for verification & tests).
    public static func readIPTCKeywords(from url: URL) -> [String] {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            return []
        }
        return readKeywords(fromSource: source)
    }

    private static func readKeywords(fromSource source: CGImageSource) -> [String] {
        var result: [String] = []

        if let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
           let iptc = props[kCGImagePropertyIPTCDictionary] as? [CFString: Any] {
            if let list = iptc[kCGImagePropertyIPTCKeywords] as? [String] {
                for kw in list where !kw.isEmpty && !result.contains(kw) {
                    result.append(kw)
                }
            } else if let single = iptc[kCGImagePropertyIPTCKeywords] as? String, !single.isEmpty, !result.contains(single) {
                result.append(single)
            }
        }

        if let meta = CGImageSourceCopyMetadataAtIndex(source, 0, nil),
           let subjectTag = CGImageMetadataCopyTagWithPath(meta, nil, "dc:subject" as CFString),
           let rawVal = CGImageMetadataTagCopyValue(subjectTag) {
            if let items = rawVal as? [Any] {
                for item in items {
                    if let str = item as? String, !str.isEmpty, !result.contains(str) {
                        result.append(str)
                    } else if CFGetTypeID(item as CFTypeRef) == CGImageMetadataTagGetTypeID() {
                        let nestedTag = item as! CGImageMetadataTag
                        if let str = CGImageMetadataTagCopyValue(nestedTag) as? String, !str.isEmpty, !result.contains(str) {
                            result.append(str)
                        }
                    }
                }
            } else if let str = rawVal as? String, !str.isEmpty, !result.contains(str) {
                result.append(str)
            }
        }

        return result
    }
}
