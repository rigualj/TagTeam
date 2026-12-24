import Accelerate
import CoreGraphics
import Foundation
import ImageIO
import Vision

/// Deterministic, 100% local, zero-generative-AI sports jersey number detector built on Apple `Vision`.
///
/// Pipeline per image:
/// 1. Decode upright image (respecting EXIF orientation).
/// 2. Detect human bounding boxes (`VNDetectHumanRectanglesRequest`) + body pose landmarks (`VNDetectHumanBodyPoseRequest`).
/// 3. Isolate each player's full-resolution chest/back torso crop (with automatic deskew if leaning/diving).
/// 4. Score focus/sharpness on each torso crop to identify primary vs background players.
/// 5. Run accurate numeric-filtered OCR (`VNRecognizeTextRequest`, `usesLanguageCorrection = false`),
///    with an automatic contrast-enhanced second pass for backlit jerseys or volleyball net occlusion.
/// 6. Deduplicate, apply optional team roster filter, and rank the primary subject.
public final class JerseyDetector: Sendable {
    public init() {}

    public func analyzeImage(at url: URL, config: TagTeamConfig = TagTeamConfig()) throws -> PhotoAnalysisResult {
        let startTime = CFAbsoluteTimeGetCurrent()
        let uprightImage = try decodeUprightCGImage(at: url)
        let imgW = uprightImage.width
        let imgH = uprightImage.height

        // Build a fast analysis-sized image for Stage 1 (person + pose detection) while keeping full-res for torso crops
        let stage1Image = makeStage1AnalysisImage(from: uprightImage, maxLongEdge: 1600)

        let candidates = try detectPlayerTorsos(in: stage1Image, minPlayerHeight: config.minPlayerHeightFraction)

        var rawDetections: [JerseyDetection] = []
        rawDetections.reserveCapacity(candidates.count)

        for candidate in candidates {
            guard let croppedTorso = cropTorsoImage(
                from: uprightImage,
                torsoRect: candidate.torsoBox,
                deskewAngleRadians: candidate.deskewRadians,
                maxDimension: 960
            ) else {
                continue
            }

            let sharpness = computeSharpnessScore(of: croppedTorso)

            // Pass 1: native full-resolution torso crop OCR
            var bestMatch = runTorsoOCR(
                on: croppedTorso,
                torsoBox: candidate.torsoBox,
                source: candidate.fromPose ? .poseTorsoOCR : .upperBodyOCR,
                rosterFilter: config.rosterFilter
            )

            // Pass 2: deterministic contrast-enhanced grayscale pass (helps dark jerseys, gym glare, net mesh)
            if config.enableEnhancedSecondPass,
               (bestMatch == nil || (bestMatch?.confidence ?? 0) < max(config.minConfidence, 0.62)),
               let enhanced = makeContrastEnhancedImage(from: croppedTorso) {
                if let pass2Match = runTorsoOCR(
                    on: enhanced,
                    torsoBox: candidate.torsoBox,
                    source: .enhancedTorsoOCR,
                    rosterFilter: config.rosterFilter
                ) {
                    if let existing = bestMatch {
                        if pass2Match.confidence > existing.confidence {
                            bestMatch = pass2Match
                        }
                    } else {
                        bestMatch = pass2Match
                    }
                }
            }

            if let match = bestMatch, match.confidence >= config.minConfidence {
                rawDetections.append(JerseyDetection(
                    number: match.number,
                    confidence: match.confidence,
                    personBox: candidate.personBox,
                    torsoBox: candidate.torsoBox,
                    textBox: match.textBoxInFullImage,
                    sharpnessScore: sharpness,
                    isPrimarySubject: false,
                    source: match.source
                ))
            }
        }

        // Deduplicate overlapping detections of the same player
        var deduplicated = deduplicateDetections(rawDetections)

        // Identify the primary in-focus subject (weighted combination of torso size, sharpness, and confidence)
        if !deduplicated.isEmpty {
            let bestIndex = deduplicated.indices.max { lhsIdx, rhsIdx in
                primaryRankScore(deduplicated[lhsIdx]) < primaryRankScore(deduplicated[rhsIdx])
            }
            if let bestIndex {
                deduplicated[bestIndex].isPrimarySubject = true
            }
        }

        // Apply multi-player policy
        if config.multiPlayerPolicy == .primarySubjectOnly,
           let primary = deduplicated.first(where: \.isPrimarySubject) {
            deduplicated = [primary]
        }

        // Sort detections cleanly: primary first, then by jersey number
        deduplicated.sort { lhs, rhs in
            if lhs.isPrimarySubject != rhs.isPrimarySubject {
                return lhs.isPrimarySubject
            }
            return JerseyNumberParser.compareNumbers(lhs.number, rhs.number)
        }

        return PhotoAnalysisResult(
            sourceURL: url,
            imageWidth: imgW,
            imageHeight: imgH,
            detectedPlayerCount: candidates.count,
            detections: deduplicated,
            durationSeconds: CFAbsoluteTimeGetCurrent() - startTime
        )
    }

    // MARK: - Stage 1: Person & Torso Detection

    private struct TorsoCandidate {
        let personBox: NormalizedRect
        let torsoBox: NormalizedRect
        let deskewRadians: Double
        let fromPose: Bool
    }

    private func detectPlayerTorsos(in image: CGImage, minPlayerHeight: Double) throws -> [TorsoCandidate] {
        let humanRequest = VNDetectHumanRectanglesRequest()
        humanRequest.upperBodyOnly = false

        let poseRequest = VNDetectHumanBodyPoseRequest()

        let handler = VNImageRequestHandler(cgImage: image, orientation: .up, options: [:])
        do {
            try handler.perform([humanRequest, poseRequest])
        } catch {
            throw TagTeamError.visionAnalysisFailed(error.localizedDescription)
        }

        let humanBoxes: [NormalizedRect] = (humanRequest.results ?? [])
            .map { NormalizedRect.fromVision($0.boundingBox) }
            .filter { $0.height >= minPlayerHeight && $0.width >= 0.03 }

        struct PoseTorso {
            let torsoBox: NormalizedRect
            let approxPersonBox: NormalizedRect
            let deskewRadians: Double
        }

        var poseTorsos: [PoseTorso] = []
        for pose in (poseRequest.results ?? []) {
            if let pt = extractPoseTorso(from: pose), pt.approxPersonBox.height >= minPlayerHeight * 0.75 {
                poseTorsos.append(PoseTorso(
                    torsoBox: pt.torsoBox,
                    approxPersonBox: pt.approxPersonBox,
                    deskewRadians: pt.deskewRadians
                ))
            }
        }

        var candidates: [TorsoCandidate] = []
        var usedPoseIndices: Set<Int> = []

        // Pair each human rectangle with the best overlapping body pose torso
        for personBox in humanBoxes {
            var matchedPoseIdx: Int?
            var bestOverlap = 0.0

            for (idx, pt) in poseTorsos.enumerated() where !usedPoseIndices.contains(idx) {
                let cx = pt.torsoBox.centerX
                let cy = pt.torsoBox.centerY
                let inside = (cx >= personBox.x && cx <= personBox.x + personBox.width &&
                              cy >= personBox.y && cy <= personBox.y + personBox.height)
                let score = inside ? (0.5 + personBox.iou(with: pt.approxPersonBox)) : personBox.iou(with: pt.approxPersonBox)
                if score > bestOverlap && score > 0.15 {
                    bestOverlap = score
                    matchedPoseIdx = idx
                }
            }

            if let idx = matchedPoseIdx {
                usedPoseIndices.insert(idx)
                let pt = poseTorsos[idx]
                candidates.append(TorsoCandidate(
                    personBox: personBox,
                    torsoBox: pt.torsoBox,
                    deskewRadians: pt.deskewRadians,
                    fromPose: true
                ))
            } else {
                // Fallback upper-torso crop inside the detected human bounding box
                let torso = fallbackTorsoBox(from: personBox)
                candidates.append(TorsoCandidate(
                    personBox: personBox,
                    torsoBox: torso,
                    deskewRadians: 0.0,
                    fromPose: false
                ))
            }
        }

        // Also include any pose-detected players missed by human rectangle detector (e.g. partially behind a volleyball net)
        for (idx, pt) in poseTorsos.enumerated() where !usedPoseIndices.contains(idx) {
            if pt.torsoBox.height >= minPlayerHeight * 0.35 {
                candidates.append(TorsoCandidate(
                    personBox: pt.approxPersonBox,
                    torsoBox: pt.torsoBox,
                    deskewRadians: pt.deskewRadians,
                    fromPose: true
                ))
            }
        }

        // Cap to top 16 largest players to keep crowd scenes snappy
        if candidates.count > 16 {
            candidates.sort { $0.personBox.area > $1.personBox.area }
            candidates = Array(candidates.prefix(16))
        }

        return candidates
    }

    private func extractPoseTorso(
        from observation: VNHumanBodyPoseObservation
    ) -> (torsoBox: NormalizedRect, approxPersonBox: NormalizedRect, deskewRadians: Double)? {
        guard let points = try? observation.recognizedPoints(.all) else { return nil }

        func validPoint(_ key: VNHumanBodyPoseObservation.JointName, minConf: Float = 0.28) -> CGPoint? {
            guard let pt = points[key], pt.confidence >= minConf else { return nil }
            // Convert Vision bottom-left (0...1) to top-left (0...1)
            return CGPoint(x: pt.location.x, y: 1.0 - pt.location.y)
        }

        let ls = validPoint(.leftShoulder)
        let rs = validPoint(.rightShoulder)
        let neck = validPoint(.neck)
        let lh = validPoint(.leftHip)
        let rh = validPoint(.rightHip)
        let root = validPoint(.root)

        let upperPts = [ls, rs, neck].compactMap { $0 }
        let lowerPts = [lh, rh, root].compactMap { $0 }
        guard !upperPts.isEmpty else { return nil }

        let allTorsoPts = upperPts + lowerPts
        guard allTorsoPts.count >= 2 else { return nil }

        var minX = allTorsoPts.map(\.x).min()!
        var maxX = allTorsoPts.map(\.x).max()!
        var minY = allTorsoPts.map(\.y).min()!
        var maxY = allTorsoPts.map(\.y).max()!

        let rawW = maxX - minX

        // If hips were occluded (e.g. behind net or cropped waist-up), estimate torso height from shoulder width
        if lowerPts.isEmpty {
            let shoulderSpan = max(0.06, rawW)
            maxY = min(1.0, minY + shoulderSpan * 1.35)
        }

        let torsoW = max(rawW, (maxY - minY) * 0.55)
        let torsoH = max(maxY - minY, torsoW * 0.75)

        // Add breathing room around shoulders & waist so large chest/back jersey numbers are never clipped
        let padX = torsoW * 0.26
        let padTop = torsoH * 0.16
        let padBottom = torsoH * 0.20

        let cx = (minX + maxX) * 0.5
        minX = max(0.0, cx - torsoW * 0.5 - padX)
        maxX = min(1.0, cx + torsoW * 0.5 + padX)
        minY = max(0.0, minY - padTop)
        maxY = min(1.0, maxY + padBottom)

        let torsoBox = NormalizedRect(
            x: Double(minX),
            y: Double(minY),
            width: Double(max(0.02, maxX - minX)),
            height: Double(max(0.02, maxY - minY))
        )

        // Estimate full person box from all visible keypoints for matching & display
        let allVisible = points.values
            .filter { $0.confidence >= 0.25 }
            .map { CGPoint(x: $0.location.x, y: 1.0 - $0.location.y) }
        let pMinX = max(0.0, (allVisible.map(\.x).min() ?? minX) - 0.03)
        let pMaxX = min(1.0, (allVisible.map(\.x).max() ?? maxX) + 0.03)
        let pMinY = max(0.0, (allVisible.map(\.y).min() ?? minY) - 0.05)
        let pMaxY = min(1.0, (allVisible.map(\.y).max() ?? maxY) + 0.05)

        let approxPersonBox = NormalizedRect(
            x: Double(pMinX),
            y: Double(pMinY),
            width: Double(max(torsoBox.width, pMaxX - pMinX)),
            height: Double(max(torsoBox.height * 1.4, pMaxY - pMinY))
        )

        // Estimate torso tilt angle from spine vector (neck/shoulder-mid -> hip-mid)
        var deskewRadians = 0.0
        if !lowerPts.isEmpty {
            let upperCenter = CGPoint(
                x: upperPts.map(\.x).reduce(0, +) / CGFloat(upperPts.count),
                y: upperPts.map(\.y).reduce(0, +) / CGFloat(upperPts.count)
            )
            let lowerCenter = CGPoint(
                x: lowerPts.map(\.x).reduce(0, +) / CGFloat(lowerPts.count),
                y: lowerPts.map(\.y).reduce(0, +) / CGFloat(lowerPts.count)
            )
            let dx = Double(lowerCenter.x - upperCenter.x)
            let dy = Double(lowerCenter.y - upperCenter.y)
            // Upright spine points straight down (dx = 0, dy > 0)
            let tilt = atan2(dx, dy)
            // Only deskew moderate tilts (12°...55°) like diving/leaning digs without flipping upside-down
            if abs(tilt) >= 0.21 && abs(tilt) <= 0.96 {
                deskewRadians = tilt
            }
        }

        return (torsoBox, approxPersonBox, deskewRadians)
    }

    private func fallbackTorsoBox(from personBox: NormalizedRect) -> NormalizedRect {
        // Chest/back jersey typically occupies vertical 14%..68% and horizontal 8%..92% of the full human box
        let tx = personBox.x + personBox.width * 0.08
        let ty = personBox.y + personBox.height * 0.14
        let tw = personBox.width * 0.84
        let th = personBox.height * 0.56
        return NormalizedRect(x: tx, y: ty, width: tw, height: th)
    }

    // MARK: - Stage 2: Torso Cropping, Deskew & Contrast Enhancement

    private func cropTorsoImage(
        from fullImage: CGImage,
        torsoRect: NormalizedRect,
        deskewAngleRadians: Double,
        maxDimension: Int
    ) -> CGImage? {
        let cropRect = torsoRect.toPixelRect(imageWidth: fullImage.width, imageHeight: fullImage.height)
        guard cropRect.width >= 16, cropRect.height >= 16,
              let cropped = fullImage.cropping(to: cropRect) else {
            return nil
        }

        let targetW: Int
        let targetH: Int
        let longEdge = max(cropped.width, cropped.height)
        if longEdge > maxDimension {
            let scale = Double(maxDimension) / Double(longEdge)
            targetW = max(16, Int((Double(cropped.width) * scale).rounded()))
            targetH = max(16, Int((Double(cropped.height) * scale).rounded()))
        } else {
            targetW = cropped.width
            targetH = cropped.height
        }

        if abs(deskewAngleRadians) < 0.01 && targetW == cropped.width && targetH == cropped.height {
            return cropped
        }

        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        guard let ctx = CGContext(
            data: nil,
            width: targetW,
            height: targetH,
            bitsPerComponent: 8,
            bytesPerRow: targetW * 4,
            space: cs,
            bitmapInfo: bitmapInfo
        ) else {
            return cropped
        }

        ctx.interpolationQuality = .high
        if abs(deskewAngleRadians) >= 0.01 {
            ctx.translateBy(x: CGFloat(targetW) * 0.5, y: CGFloat(targetH) * 0.5)
            ctx.rotate(by: CGFloat(deskewAngleRadians))
            ctx.draw(
                cropped,
                in: CGRect(
                    x: -CGFloat(targetW) * 0.5,
                    y: -CGFloat(targetH) * 0.5,
                    width: CGFloat(targetW),
                    height: CGFloat(targetH)
                )
            )
        } else {
            ctx.draw(cropped, in: CGRect(x: 0, y: 0, width: targetW, height: targetH))
        }

        return ctx.makeImage() ?? cropped
    }

    /// Deterministic local-contrast stretched grayscale image (auto-levels 2%–98% + subtle edge boost)
    /// to help Vision read low-contrast numbers on dark jerseys or through volleyball nets.
    private func makeContrastEnhancedImage(from torsoImage: CGImage) -> CGImage? {
        let w = torsoImage.width
        let h = torsoImage.height
        guard w >= 16, h >= 16 else { return nil }

        let graySpace = CGColorSpaceCreateDeviceGray()
        var pixels = [UInt8](repeating: 0, count: w * h)
        guard let ctx = CGContext(
            data: &pixels,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w,
            space: graySpace,
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else {
            return nil
        }
        ctx.draw(torsoImage, in: CGRect(x: 0, y: 0, width: w, height: h))

        // Build histogram & find 2nd and 98th percentiles for deterministic contrast normalization
        var hist = [Int](repeating: 0, count: 256)
        for p in pixels {
            hist[Int(p)] += 1
        }
        let total = w * h
        let lowTarget = max(1, total / 50)
        let highTarget = total - lowTarget

        var accum = 0
        var lowVal = 0
        for level in 0..<256 {
            accum += hist[level]
            if accum >= lowTarget {
                lowVal = level
                break
            }
        }
        accum = 0
        var highVal = 255
        for level in 0..<256 {
            accum += hist[level]
            if accum >= highTarget {
                highVal = level
                break
            }
        }

        let span = max(16, highVal - lowVal)
        var lut = [UInt8](repeating: 0, count: 256)
        for level in 0..<256 {
            let norm = Double(level - lowVal) / Double(span)
            // Mild S-curve contrast boost to separate jersey digits from fabric folds
            let clamped = min(max(norm, 0.0), 1.0)
            let curved = clamped * clamped * (3.0 - 2.0 * clamped)
            let blended = clamped * 0.55 + curved * 0.45
            lut[level] = UInt8(min(max(Int((blended * 255.0).rounded()), 0), 255))
        }

        for idx in 0..<pixels.count {
            pixels[idx] = lut[Int(pixels[idx])]
        }

        // Mild unsharp boost (3x3 box blur subtract) to sharpen digit edges
        var blurred = [UInt8](repeating: 0, count: w * h)
        pixels.withUnsafeMutableBufferPointer { srcBuf in
            blurred.withUnsafeMutableBufferPointer { dstBuf in
                var src = vImage_Buffer(
                    data: srcBuf.baseAddress!,
                    height: vImagePixelCount(h),
                    width: vImagePixelCount(w),
                    rowBytes: w
                )
                var dst = vImage_Buffer(
                    data: dstBuf.baseAddress!,
                    height: vImagePixelCount(h),
                    width: vImagePixelCount(w),
                    rowBytes: w
                )
                _ = vImageBoxConvolve_Planar8(&src, &dst, nil, 0, 0, 5, 5, 0, vImage_Flags(kvImageEdgeExtend))
            }
        }

        for idx in 0..<pixels.count {
            let detail = Int(pixels[idx]) - Int(blurred[idx])
            let sharpened = Int(pixels[idx]) + Int(Double(detail) * 0.85)
            pixels[idx] = UInt8(min(max(sharpened, 0), 255))
        }

        guard let provider = CGDataProvider(data: Data(pixels) as CFData) else { return nil }
        return CGImage(
            width: w,
            height: h,
            bitsPerComponent: 8,
            bitsPerPixel: 8,
            bytesPerRow: w,
            space: graySpace,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }

    // MARK: - Stage 3: Full-Resolution Torso OCR

    private struct TorsoOCRMatch {
        let number: String
        let confidence: Double
        let textBoxInFullImage: NormalizedRect
        let source: DetectionSource
    }

    private func runTorsoOCR(
        on torsoImage: CGImage,
        torsoBox: NormalizedRect,
        source: DetectionSource,
        rosterFilter: Set<String>
    ) -> TorsoOCRMatch? {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        request.minimumTextHeight = 0.08
        request.recognitionLanguages = ["en-US"]

        let handler = VNImageRequestHandler(cgImage: torsoImage, orientation: .up, options: [:])
        do {
            try handler.perform([request])
        } catch {
            return nil
        }

        guard let observations = request.results, !observations.isEmpty else {
            return nil
        }

        var best: TorsoOCRMatch?
        var bestRank = -1.0

        for obs in observations {
            let localRect = NormalizedRect.fromVision(obs.boundingBox)
            // Reject tiny noise or ultra-wide banner strips
            guard localRect.height >= 0.075, localRect.width <= 0.92 else { continue }
            let aspect = localRect.width / max(0.001, localRect.height)
            guard aspect >= 0.22 && aspect <= 3.6 else { continue }

            let candidates = obs.topCandidates(3)
            for (candIndex, cand) in candidates.enumerated() {
                guard let parsed = JerseyNumberParser.extractFromOCRCandidate(cand.string) else {
                    continue
                }
                if !rosterFilter.isEmpty && !rosterFilter.contains(parsed.number) {
                    continue
                }

                // Slight penalty for 2nd/3rd OCR candidate rank and enhanced pass
                let rankFactor = candIndex == 0 ? 1.0 : (candIndex == 1 ? 0.90 : 0.82)
                let passFactor = (source == .enhancedTorsoOCR) ? 0.94 : 1.0

                // Jersey numbers tend to sit near the horizontal center of the torso and have solid height
                let centerBias = 1.0 - min(0.25, abs(localRect.centerX - 0.5) * 0.45)
                let sizeScore = min(1.0, localRect.height / 0.22)

                let finalConf = min(1.0, Double(cand.confidence) * parsed.qualityFactor * rankFactor * passFactor)
                let rankScore = finalConf * (0.65 + 0.20 * sizeScore + 0.15 * centerBias)

                if rankScore > bestRank {
                    bestRank = rankScore
                    let fullImageTextBox = NormalizedRect(
                        x: torsoBox.x + localRect.x * torsoBox.width,
                        y: torsoBox.y + localRect.y * torsoBox.height,
                        width: localRect.width * torsoBox.width,
                        height: localRect.height * torsoBox.height
                    )
                    best = TorsoOCRMatch(
                        number: parsed.number,
                        confidence: finalConf,
                        textBoxInFullImage: fullImageTextBox,
                        source: source
                    )
                }
                break // Once a top candidate yields a valid jersey number for this box, move on
            }
        }

        return best
    }

    // MARK: - Sharpness, Deduplication & Ranking Helpers

    /// Fast deterministic edge-gradient focus metric on a downscaled torso crop.
    private func computeSharpnessScore(of image: CGImage) -> Double {
        let targetW = min(image.width, 160)
        let targetH = max(8, Int((Double(image.height) * Double(targetW) / Double(max(1, image.width))).rounded()))
        let graySpace = CGColorSpaceCreateDeviceGray()
        var pixels = [UInt8](repeating: 0, count: targetW * targetH)
        guard let ctx = CGContext(
            data: &pixels,
            width: targetW,
            height: targetH,
            bitsPerComponent: 8,
            bytesPerRow: targetW,
            space: graySpace,
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else {
            return 0.0
        }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: targetW, height: targetH))

        guard targetW > 2, targetH > 2 else { return 0.0 }
        var sumSq: Double = 0.0
        var count = 0
        for y in 1..<(targetH - 1) {
            let row = y * targetW
            for x in 1..<(targetW - 1) {
                let c = Int(pixels[row + x])
                let lap = abs(
                    4 * c
                    - Int(pixels[row + x - 1])
                    - Int(pixels[row + x + 1])
                    - Int(pixels[row - targetW + x])
                    - Int(pixels[row + targetW + x])
                )
                let norm = Double(lap) / 255.0
                sumSq += norm * norm
                count += 1
            }
        }
        guard count > 0 else { return 0.0 }
        return min(1.0, sqrt(sumSq / Double(count)) * 5.0)
    }

    private func primaryRankScore(_ detection: JerseyDetection) -> Double {
        let boxArea = detection.personBox?.area ?? detection.torsoBox?.area ?? 0.01
        let areaScore = min(1.0, sqrt(boxArea) * 2.2)
        return areaScore * 0.45 + detection.sharpnessScore * 0.35 + detection.confidence * 0.20
    }

    private func deduplicateDetections(_ detections: [JerseyDetection]) -> [JerseyDetection] {
        let sorted = detections.sorted { $0.confidence > $1.confidence }
        var kept: [JerseyDetection] = []

        for candidate in sorted {
            let isDuplicate = kept.contains { existing in
                if let a = candidate.torsoBox, let b = existing.torsoBox, a.iou(with: b) > 0.42 {
                    return true
                }
                if existing.number == candidate.number,
                   let a = candidate.personBox, let b = existing.personBox, a.iou(with: b) > 0.35 {
                    return true
                }
                return false
            }
            if !isDuplicate {
                kept.append(candidate)
            }
        }
        return kept
    }

    // MARK: - Upright Image Decoding

    private func decodeUprightCGImage(at url: URL) throws -> CGImage {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            throw TagTeamError.unreadableImage(url)
        }
        let props = (CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]) ?? [:]
        let rawOrientation = (props[kCGImagePropertyOrientation] as? UInt32)
            ?? ((props[kCGImagePropertyTIFFDictionary] as? [CFString: Any])?[kCGImagePropertyTIFFOrientation] as? UInt32)
            ?? 1

        let decodeOptions: [CFString: Any] = [
            kCGImageSourceShouldCache: false,
            kCGImageSourceShouldCacheImmediately: false
        ]
        guard let decoded = CGImageSourceCreateImageAtIndex(source, 0, decodeOptions as CFDictionary) else {
            throw TagTeamError.unreadableImage(url)
        }

        guard rawOrientation != 1, let cgOrientation = CGImagePropertyOrientation(rawValue: rawOrientation) else {
            return decoded
        }

        return applyOrientation(cgOrientation, to: decoded) ?? decoded
    }

    private func applyOrientation(_ orientation: CGImagePropertyOrientation, to image: CGImage) -> CGImage? {
        let w = CGFloat(image.width)
        let h = CGFloat(image.height)
        let swapsAxes = (orientation == .left || orientation == .right || orientation == .leftMirrored || orientation == .rightMirrored)
        let outW = Int(swapsAxes ? h : w)
        let outH = Int(swapsAxes ? w : h)

        let cs = image.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        guard let ctx = CGContext(
            data: nil,
            width: outW,
            height: outH,
            bitsPerComponent: 8,
            bytesPerRow: outW * 4,
            space: cs,
            bitmapInfo: bitmapInfo
        ) else {
            return nil
        }

        var transform = CGAffineTransform.identity
        switch orientation {
        case .up:
            break
        case .upMirrored:
            transform = transform.translatedBy(x: w, y: 0).scaledBy(x: -1, y: 1)
        case .down:
            transform = transform.translatedBy(x: w, y: h).rotated(by: .pi)
        case .downMirrored:
            transform = transform.translatedBy(x: 0, y: h).scaledBy(x: 1, y: -1)
        case .leftMirrored:
            transform = transform.translatedBy(x: h, y: w).rotated(by: .pi * 0.5).scaledBy(x: -1, y: 1)
        case .right:
            transform = transform.translatedBy(x: 0, y: w).rotated(by: -.pi * 0.5)
        case .rightMirrored:
            transform = transform.rotated(by: -.pi * 0.5).scaledBy(x: -1, y: 1)
        case .left:
            transform = transform.translatedBy(x: h, y: 0).rotated(by: .pi * 0.5)
        }

        ctx.concatenate(transform)
        ctx.interpolationQuality = .none
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage()
    }

    private func makeStage1AnalysisImage(from image: CGImage, maxLongEdge: Int) -> CGImage {
        let longEdge = max(image.width, image.height)
        guard longEdge > maxLongEdge else { return image }
        let scale = Double(maxLongEdge) / Double(longEdge)
        let outW = max(64, Int((Double(image.width) * scale).rounded()))
        let outH = max(64, Int((Double(image.height) * scale).rounded()))
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        guard let ctx = CGContext(
            data: nil,
            width: outW,
            height: outH,
            bitsPerComponent: 8,
            bytesPerRow: outW * 4,
            space: cs,
            bitmapInfo: bitmapInfo
        ) else {
            return image
        }
        ctx.interpolationQuality = .medium
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: outW, height: outH))
        return ctx.makeImage() ?? image
    }
}
