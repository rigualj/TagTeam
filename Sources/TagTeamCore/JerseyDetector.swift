import Accelerate
import CoreGraphics
import Foundation
import ImageIO
import Vision

/// Deterministic, 100% local, zero-generative-AI sports jersey number detector built on Apple `Vision`.
///
/// Pipeline per image:
/// 1. Decode upright image (respecting EXIF orientation).
/// 2. Detect human bounding boxes (`VNDetectHumanRectanglesRequest`) + body pose landmarks (`VNDetectHumanBodyPoseRequest`)
///    with strict geometry validation so noisy keypoints never span across adjacent players.
/// 3. Isolate each player's full-resolution chest/back torso crop (with automatic deskew if leaning/diving).
/// 4. Score focus/sharpness on each torso crop to identify primary vs background players.
/// 5. Run English-locked numeric-filtered OCR (`VNRecognizeTextRequest`, `usesLanguageCorrection = false`,
///    `automaticallyDetectsLanguage = false`):
///    - Pass 1: native full-resolution torso crop (fast & accurate for large foreground jerseys).
///    - Pass 2: 512px white-padded quiet-zone torso crop (dramatically improves recall on standalone 1–2 digit athletic numbers).
///    - Pass 3 (optional): deterministic local-contrast boosted pass for backlit gyms / dark jerseys / net mesh.
/// 6. Deduplicate, apply optional team roster filter, and rank the primary subject.
public final class JerseyDetector: Sendable {
    public init() {}

    public func analyzeImage(at url: URL, config: TagTeamConfig = TagTeamConfig()) throws -> PhotoAnalysisResult {
        let startTime = CFAbsoluteTimeGetCurrent()
        let uprightImage = try decodeUprightCGImage(at: url)
        let imgW = uprightImage.width
        let imgH = uprightImage.height

        // Fast analysis-sized image for Stage 1 (person + pose detection) while keeping full-res for torso crops
        let stage1Image = makeStage1AnalysisImage(from: uprightImage, maxLongEdge: 1600)

        let candidates = try detectPlayerTorsos(in: stage1Image, minPlayerHeight: config.minPlayerHeightFraction)

        var rawDetections: [JerseyDetection] = []
        rawDetections.reserveCapacity(candidates.count)

        for candidate in candidates {
            guard let croppedTorso = cropTorsoImage(
                from: uprightImage,
                torsoRect: candidate.torsoBox,
                deskewAngleRadians: 0.0,
                maxDimension: 960
            ) else {
                continue
            }

            let sharpness = computeSharpnessScore(of: croppedTorso)

            // Pass 1: native unrotated full-resolution torso crop OCR
            var bestMatch = runTorsoOCR(
                on: croppedTorso,
                torsoBox: candidate.torsoBox,
                paddingFraction: 0.0,
                source: candidate.fromPose ? .poseTorsoOCR : .upperBodyOCR,
                rosterFilter: config.rosterFilter
            )

            // Pass 2: 512px white-padded quiet-zone unrotated crop (unlocks standalone single-digit athletic numbers like "2", "4")
            if bestMatch == nil || (bestMatch?.confidence ?? 0) < 0.80 {
                let padFraction: CGFloat = 0.35
                if let paddedTorso = makePaddedScaledImage(
                    from: croppedTorso,
                    targetLongEdge: 512,
                    paddingFraction: padFraction,
                    backgroundWhite: 1.0
                ),
                   let pass2Match = runTorsoOCR(
                    on: paddedTorso,
                    torsoBox: candidate.torsoBox,
                    paddingFraction: Double(padFraction),
                    source: candidate.fromPose ? .poseTorsoOCR : .upperBodyOCR,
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

            // Pass 2b: if player is strongly leaning/diving (>= 22°) and unrotated missed, try deskewed torso crop
            if bestMatch == nil,
               abs(candidate.deskewRadians) >= 0.38,
               let deskewedTorso = cropTorsoImage(
                from: uprightImage,
                torsoRect: candidate.torsoBox,
                deskewAngleRadians: candidate.deskewRadians,
                maxDimension: 640
               ),
               let paddedDeskewed = makePaddedScaledImage(
                from: deskewedTorso,
                targetLongEdge: 512,
                paddingFraction: 0.35,
                backgroundWhite: 1.0
               ),
               let deskewMatch = runTorsoOCR(
                on: paddedDeskewed,
                torsoBox: candidate.torsoBox,
                paddingFraction: 0.35,
                source: candidate.fromPose ? .poseTorsoOCR : .upperBodyOCR,
                rosterFilter: config.rosterFilter
               ) {
                bestMatch = deskewMatch
            }

            // Pass 3: deterministic contrast-enhanced grayscale pass (helps dark jerseys, gym glare, net mesh)
            if config.enableEnhancedSecondPass,
               (bestMatch == nil || (bestMatch?.confidence ?? 0) < max(config.minConfidence, 0.65)),
               let enhanced = makeContrastEnhancedImage(from: croppedTorso),
               let paddedEnhanced = makePaddedScaledImage(
                from: enhanced,
                targetLongEdge: 512,
                paddingFraction: 0.30,
                backgroundWhite: 1.0
               ) {
                if let pass3Match = runTorsoOCR(
                    on: paddedEnhanced,
                    torsoBox: candidate.torsoBox,
                    paddingFraction: 0.30,
                    source: .enhancedTorsoOCR,
                    rosterFilter: config.rosterFilter
                ) {
                    if let existing = bestMatch {
                        if pass3Match.confidence > existing.confidence {
                            bestMatch = pass3Match
                        }
                    } else {
                        bestMatch = pass3Match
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
            if let pt = extractPoseTorso(from: pose),
               pt.approxPersonBox.height >= minPlayerHeight * 0.75 {
                poseTorsos.append(PoseTorso(
                    torsoBox: pt.torsoBox,
                    approxPersonBox: pt.approxPersonBox,
                    deskewRadians: pt.deskewRadians
                ))
            }
        }

        var candidates: [TorsoCandidate] = []
        var usedPoseIndices: Set<Int> = []

        // Pair each human rectangle with the best overlapping, geometrically valid body pose torso
        for personBox in humanBoxes {
            var matchedPoseIdx: Int?
            var bestOverlap = 0.0

            for (idx, pt) in poseTorsos.enumerated() where !usedPoseIndices.contains(idx) {
                // Reject poses whose torso box spills far outside this human rectangle (cross-player keypoint noise)
                guard pt.torsoBox.width <= personBox.width * 1.18,
                      pt.torsoBox.height <= personBox.height * 0.85 else {
                    continue
                }
                let cx = pt.torsoBox.centerX
                let cy = pt.torsoBox.centerY
                let inside = (cx >= personBox.x && cx <= personBox.x + personBox.width &&
                              cy >= personBox.y && cy <= personBox.y + personBox.height)
                let score = inside ? (0.5 + personBox.iou(with: pt.approxPersonBox)) : personBox.iou(with: pt.approxPersonBox)
                if score > bestOverlap && score > 0.20 {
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
                // Clean upper-body fallback crop inside the detected human bounding box
                let torso = fallbackTorsoBox(from: personBox)
                candidates.append(TorsoCandidate(
                    personBox: personBox,
                    torsoBox: torso,
                    deskewRadians: 0.0,
                    fromPose: false
                ))
            }
        }

        // Include pose-detected players missed by human rectangle detector (very common in volleyball action shots!)
        for (idx, pt) in poseTorsos.enumerated() where !usedPoseIndices.contains(idx) {
            if pt.torsoBox.height >= minPlayerHeight * 0.35 {
                // Skip if this pose torso is heavily covered by an already-added human box
                let alreadyCovered = candidates.contains { existing in
                    existing.torsoBox.iou(with: pt.torsoBox) > 0.45
                }
                if !alreadyCovered {
                    candidates.append(TorsoCandidate(
                        personBox: pt.approxPersonBox,
                        torsoBox: pt.torsoBox,
                        deskewRadians: pt.deskewRadians,
                        fromPose: true
                    ))
                }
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

        // Require solid keypoint confidence (>= 0.40) so noisy points don't jump onto neighboring players
        func validPoint(_ key: VNHumanBodyPoseObservation.JointName, minConf: Float = 0.40) -> CGPoint? {
            guard let pt = points[key], pt.confidence >= minConf else { return nil }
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

        // Sanity-check cross-player pose hallucination: reject if shoulder-to-hip span is impossibly wide
        var minX = allTorsoPts.map(\.x).min()!
        var maxX = allTorsoPts.map(\.x).max()!
        var minY = allTorsoPts.map(\.y).min()!
        var maxY = allTorsoPts.map(\.y).max()!

        let rawW = maxX - minX
        if lowerPts.isEmpty {
            let shoulderSpan = max(0.06, rawW)
            maxY = min(1.0, minY + shoulderSpan * 1.35)
        }

        let rawSpanH = max(0.02, maxY - minY)
        // Reject pathological cross-player skeletons spanning > 55% of frame width or extreme aspect ratios
        if rawW > 0.55 || (rawW > rawSpanH * 2.1 && rawW > 0.25) {
            return nil
        }

        let torsoW = max(rawW, rawSpanH * 0.55)
        let torsoH = max(rawSpanH, torsoW * 0.75)

        // Add breathing room around shoulders & waist so large chest/back jersey numbers are never clipped
        let padX = torsoW * 0.28
        let padTop = torsoH * 0.16
        let padBottom = torsoH * 0.18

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

        // Reject abnormally huge torso boxes caused by stray pose detections
        if torsoBox.area > 0.42 {
            return nil
        }

        // Estimate full person box from high-confidence visible keypoints for clean UI overlay
        let allVisible = points.values
            .filter { $0.confidence >= 0.40 }
            .map { CGPoint(x: $0.location.x, y: 1.0 - $0.location.y) }
        let pMinX = max(0.0, min(minX, (allVisible.map(\.x).min() ?? minX) - 0.03))
        let pMaxX = min(1.0, max(maxX, (allVisible.map(\.x).max() ?? maxX) + 0.03))
        let pMinY = max(0.0, min(minY, (allVisible.map(\.y).min() ?? minY) - 0.05))
        let pMaxY = min(1.0, max(maxY, (allVisible.map(\.y).max() ?? maxY) + 0.05))

        let approxPersonBox = NormalizedRect(
            x: Double(pMinX),
            y: Double(pMinY),
            width: Double(max(torsoBox.width, pMaxX - pMinX)),
            height: Double(max(torsoBox.height * 1.4, pMaxY - pMinY))
        )

        // Estimate torso tilt angle ONLY when we have centered spine landmarks (neck or both shoulders + hips/root)
        var deskewRadians = 0.0
        let centeredUpper: CGPoint?
        if let neck {
            centeredUpper = neck
        } else if let ls, let rs {
            centeredUpper = CGPoint(x: (ls.x + rs.x) * 0.5, y: (ls.y + rs.y) * 0.5)
        } else {
            centeredUpper = nil
        }
        let centeredLower: CGPoint?
        if let root {
            centeredLower = root
        } else if let lh, let rh {
            centeredLower = CGPoint(x: (lh.x + rh.x) * 0.5, y: (lh.y + rh.y) * 0.5)
        } else {
            centeredLower = nil
        }

        if let upperCenter = centeredUpper, let lowerCenter = centeredLower {
            let dx = Double(lowerCenter.x - upperCenter.x)
            let dy = Double(lowerCenter.y - upperCenter.y)
            let tilt = atan2(dx, dy)
            // Only deskew genuine diving/leaning tilts (22°...55°)
            if abs(tilt) >= 0.38 && abs(tilt) <= 0.96 {
                deskewRadians = tilt
            }
        }

        return (torsoBox, approxPersonBox, deskewRadians)
    }

    private func fallbackTorsoBox(from personBox: NormalizedRect) -> NormalizedRect {
        // Chest/back jersey typically occupies vertical 10%..70% and full width of the detected human box
        let tx = personBox.x
        let ty = personBox.y + personBox.height * 0.10
        let tw = personBox.width
        let th = personBox.height * 0.60
        return NormalizedRect(x: tx, y: ty, width: tw, height: th)
    }

    // MARK: - Stage 2: Torso Cropping, Padding, Deskew & Contrast Enhancement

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

    /// Scales a torso crop cleanly to `targetLongEdge` and surrounds it with a clean quiet-zone margin,
    /// which dramatically boosts Apple Vision recall on standalone 1–2 digit athletic numbers.
    private func makePaddedScaledImage(
        from image: CGImage,
        targetLongEdge: Int,
        paddingFraction: CGFloat,
        backgroundWhite: CGFloat
    ) -> CGImage? {
        let longEdge = max(1, max(image.width, image.height))
        let scale = Double(targetLongEdge) / Double(longEdge)
        let iw = max(32, Int((Double(image.width) * scale).rounded()))
        let ih = max(32, Int((Double(image.height) * scale).rounded()))
        let padX = Int((CGFloat(iw) * paddingFraction).rounded())
        let padY = Int((CGFloat(ih) * paddingFraction).rounded())
        let cw = iw + padX * 2
        let ch = ih + padY * 2

        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        guard let ctx = CGContext(
            data: nil,
            width: cw,
            height: ch,
            bitsPerComponent: 8,
            bytesPerRow: cw * 4,
            space: cs,
            bitmapInfo: bitmapInfo
        ) else {
            return nil
        }

        ctx.setFillColor(CGColor(colorSpace: cs, components: [backgroundWhite, backgroundWhite, backgroundWhite, 1.0])!)
        ctx.fill(CGRect(x: 0, y: 0, width: cw, height: ch))
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: padX, y: padY, width: iw, height: ih))
        return ctx.makeImage()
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
            let clamped = min(max(norm, 0.0), 1.0)
            let curved = clamped * clamped * (3.0 - 2.0 * clamped)
            let blended = clamped * 0.55 + curved * 0.45
            lut[level] = UInt8(min(max(Int((blended * 255.0).rounded()), 0), 255))
        }

        for idx in 0..<pixels.count {
            pixels[idx] = lut[Int(pixels[idx])]
        }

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
        paddingFraction: Double,
        source: DetectionSource,
        rosterFilter: Set<String>
    ) -> TorsoOCRMatch? {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        request.automaticallyDetectsLanguage = false
        request.recognitionLanguages = ["en-US"]
        request.minimumTextHeight = 0.0

        let handler = VNImageRequestHandler(cgImage: torsoImage, orientation: .up, options: [:])
        do {
            try handler.perform([request])
        } catch {
            return nil
        }

        guard let observations = request.results, !observations.isEmpty else {
            return nil
        }

        let contentSpan = 1.0 + 2.0 * paddingFraction
        var best: TorsoOCRMatch?
        var bestRank = -1.0

        for obs in observations {
            let rawLocal = NormalizedRect.fromVision(obs.boundingBox)
            // Un-pad coordinates back into the original torso crop's 0...1 range
            let localX = (rawLocal.x * contentSpan) - paddingFraction
            let localY = (rawLocal.y * contentSpan) - paddingFraction
            let localW = rawLocal.width * contentSpan
            let localH = rawLocal.height * contentSpan
            let localRect = NormalizedRect(x: localX, y: localY, width: localW, height: localH)

            // Reject microscopic noise or ultra-wide non-jersey strips
            guard localRect.height >= 0.045, localRect.width <= 0.94 else { continue }
            let aspect = localRect.width / max(0.001, localRect.height)
            guard aspect >= 0.20 && aspect <= 3.8 else { continue }

            let candidates = obs.topCandidates(3)
            for (candIndex, cand) in candidates.enumerated() {
                guard let parsed = JerseyNumberParser.extractFromOCRCandidate(cand.string) else {
                    continue
                }
                if !rosterFilter.isEmpty && !rosterFilter.contains(parsed.number) {
                    continue
                }

                let rankFactor = candIndex == 0 ? 1.0 : (candIndex == 1 ? 0.90 : 0.82)
                let passFactor = (source == .enhancedTorsoOCR) ? 0.94 : 1.0

                let centerBias = 1.0 - min(0.25, abs(localRect.centerX - 0.5) * 0.45)
                let sizeScore = min(1.0, localRect.height / 0.18)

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
                break
            }
        }

        return best
    }

    // MARK: - Sharpness, Deduplication & Ranking Helpers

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
