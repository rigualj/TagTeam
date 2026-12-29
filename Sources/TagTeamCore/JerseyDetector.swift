import Accelerate
import CoreGraphics
import CoreText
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
        let decoded = try decodeUprightCGImage(
            at: url,
            maxLongEdge: config.fastDecodeEnabled ? 3200 : nil
        )
        let uprightImage = decoded.image
        let captureDate = decoded.captureDate
        let imgW = uprightImage.width
        let imgH = uprightImage.height

        // Fast analysis-sized image for Stage 1 (person + pose detection) while keeping full-res for torso crops
        let stage1Image = makeStage1AnalysisImage(from: uprightImage, maxLongEdge: 1600)

        let candidates = try detectPlayerTorsos(in: stage1Image, minPlayerHeight: config.minPlayerHeightFraction)

        var rawDetections: [JerseyDetection] = []
        rawDetections.reserveCapacity(candidates.count)
        var rawUnidentified: [UnidentifiedPlayer] = []
        rawUnidentified.reserveCapacity(candidates.count)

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
            if config.minSharpness > 0.0 && sharpness < config.minSharpness {
                continue
            }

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

            // Pass 3: deterministic isolated digit-blob extraction with "NO." line anchor
            // (rescues lone single digits like "9" on jumping blockers where Vision's line detector skips isolated digits)
            if bestMatch == nil {
                if let blobMatch = runAnchoredDigitBlobPass(
                    on: croppedTorso,
                    torsoBox: candidate.torsoBox,
                    rosterFilter: config.rosterFilter
                ) {
                    bestMatch = blobMatch
                }
            }

            // Pass 4: deterministic contrast-enhanced grayscale pass (helps dark jerseys, gym glare, net mesh)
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
                let sampledColor = sampleDominantJerseyColor(
                    in: uprightImage,
                    aroundTextBox: match.textBoxInFullImage,
                    fallbackTorso: croppedTorso
                )
                // If CLI/API caller passed explicit teamJerseyColors in config, filter here;
                // GUI keeps teamJerseyColors empty during scan so users can toggle & tune color filtering instantaneously!
                if !config.teamJerseyColors.isEmpty,
                   let sampledColor,
                   !sampledColor.matches(anyOf: config.teamJerseyColors, tolerance: config.jerseyColorTolerance) {
                    continue
                }

                rawDetections.append(JerseyDetection(
                    number: match.number,
                    confidence: match.confidence,
                    personBox: candidate.personBox,
                    torsoBox: candidate.torsoBox,
                    textBox: match.textBoxInFullImage,
                    jerseyColor: sampledColor,
                    sharpnessScore: sharpness,
                    isPrimarySubject: false,
                    source: match.source
                ))
            } else {
                // Record player geometry & dominant torso color so BurstSyncEngine can safely bridge
                // occluded/glancing frames across consecutive burst shots of the same player.
                let torsoColor = sampleTorsoFabricColor(from: croppedTorso)
                rawUnidentified.append(UnidentifiedPlayer(
                    personBox: candidate.personBox,
                    torsoBox: candidate.torsoBox,
                    jerseyColor: torsoColor,
                    sharpnessScore: sharpness
                ))
            }
        }

        // Deduplicate overlapping detections of the same player
        var deduplicated = deduplicateDetections(rawDetections)

        // Keep only unidentified players that do not overlap an already-detected player (or each other)
        var unidentifiedPlayers: [UnidentifiedPlayer] = []
        for candidate in rawUnidentified.sorted(by: { $0.personBox.area > $1.personBox.area }) {
            let overlapsDetected = deduplicated.contains { det in
                if let tb = det.torsoBox, tb.iou(with: candidate.torsoBox) > 0.35 {
                    return true
                }
                if let pb = det.personBox, pb.iou(with: candidate.personBox) > 0.45 {
                    return true
                }
                return false
            }
            if overlapsDetected { continue }
            let overlapsUnidentified = unidentifiedPlayers.contains { existing in
                existing.torsoBox.iou(with: candidate.torsoBox) > 0.42
            }
            if !overlapsUnidentified {
                unidentifiedPlayers.append(candidate)
            }
        }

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
            captureDate: captureDate,
            detectedPlayerCount: candidates.count,
            detections: deduplicated,
            unidentifiedPlayers: unidentifiedPlayers,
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
    internal func makeContrastEnhancedImage(from torsoImage: CGImage) -> CGImage? {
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

    /// Isolates high-contrast digit-shaped connected components against the dominant jersey fabric color
    /// and renders smooth, anti-aliased grayscale crops beside a matching-height `"NO."` anchor so Apple
    /// Vision's text-line detector reliably reads standalone single-digit athletic numbers (e.g. `#3`, `#9`).
    private func runAnchoredDigitBlobPass(
        on torso: CGImage,
        torsoBox: NormalizedRect,
        rosterFilter: Set<String>
    ) -> TorsoOCRMatch? {
        let x0 = Int(Double(torso.width) * 0.05)
        let y0 = Int(Double(torso.height) * 0.12)
        let cw = max(16, Int(Double(torso.width) * 0.90))
        let ch = max(16, Int(Double(torso.height) * 0.68))
        let coreRect = CGRect(
            x: x0,
            y: y0,
            width: min(cw, torso.width - x0),
            height: min(ch, torso.height - y0)
        )
        guard coreRect.width >= 16, coreRect.height >= 16,
              let core = torso.cropping(to: coreRect) else {
            return nil
        }

        let scale = 200.0 / Double(max(1, core.height))
        let w = max(24, Int((Double(core.width) * scale).rounded()))
        let h = max(24, Int((Double(core.height) * scale).rounded()))
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        guard let ctx = CGContext(
            data: &rgba,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w * 4,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else {
            return nil
        }
        ctx.interpolationQuality = .high
        ctx.draw(core, in: CGRect(x: 0, y: 0, width: w, height: h))

        // Median RGB of central jersey fabric
        var rs: [UInt8] = []
        var gs: [UInt8] = []
        var bs: [UInt8] = []
        rs.reserveCapacity((w * h) / 2)
        gs.reserveCapacity((w * h) / 2)
        bs.reserveCapacity((w * h) / 2)
        for y in (h / 5)..<(h * 4 / 5) {
            for x in (w / 5)..<(w * 4 / 5) {
                let i = (y * w + x) * 4
                rs.append(rgba[i])
                gs.append(rgba[i + 1])
                bs.append(rgba[i + 2])
            }
        }
        guard !rs.isEmpty else { return nil }
        rs.sort()
        gs.sort()
        bs.sort()
        let medR = Int(rs[rs.count / 2])
        let medG = Int(gs[gs.count / 2])
        let medB = Int(bs[bs.count / 2])
        let medLuma = (medR * 299 + medG * 587 + medB * 114) / 1000

        // Run crisp mid/high ink contrast passes FIRST (best separation on 2-digit numbers & net shots),
        // falling back to 32 only for very dim hall lighting when higher contrast finds nothing.
        var passes: [(darkInk: Bool, delta: Int)] = []
        if medLuma >= 50 {
            passes.append((true, 42))
            passes.append((true, 64))
            passes.append((true, 32))
        }
        if medLuma <= 115 {
            passes.append((false, 46))
            passes.append((false, 74))
        }

        struct Blob {
            let minX, maxX, minY, maxY, count: Int
            var bw: Int { maxX - minX + 1 }
            var bh: Int { maxY - minY + 1 }
        }

        var lumas = [Int](repeating: 0, count: w * h)
        for i in 0..<(w * h) {
            let r = Int(rgba[i * 4])
            let g = Int(rgba[i * 4 + 1])
            let b = Int(rgba[i * 4 + 2])
            lumas[i] = (r * 299 + g * 587 + b * 114) / 1000
        }

        for (darkInk, delta) in passes {
            var binary = [UInt8](repeating: 0, count: w * h)
            let minDist = Double(delta)
            for y in 0..<h {
                for x in 0..<w {
                    let idx = y * w + x
                    let i = idx * 4
                    let r = Int(rgba[i])
                    let g = Int(rgba[i + 1])
                    let b = Int(rgba[i + 2])
                    let luma = lumas[idx]
                    let dr = r - medR
                    let dg = g - medG
                    let db = b - medB
                    let colorDist = sqrt(Double(dr * dr + dg * dg + db * db))
                    let isInk = darkInk
                        ? (luma < medLuma - delta && colorDist > minDist)
                        : (luma > medLuma + delta && colorDist > minDist)
                    if isInk {
                        binary[idx] = 1
                    }
                }
            }

            var visited = [UInt8](repeating: 0, count: w * h)
            var blobs: [Blob] = []
            for y in 0..<h {
                for x in 0..<w {
                    let idx = y * w + x
                    guard binary[idx] == 1 && visited[idx] == 0 else { continue }
                    var stack = [(x, y)]
                    visited[idx] = 1
                    var minX = x, maxX = x, minY = y, maxY = y, cnt = 0
                    while let (cx, cy) = stack.popLast() {
                        cnt += 1
                        if cx < minX { minX = cx }
                        if cx > maxX { maxX = cx }
                        if cy < minY { minY = cy }
                        if cy > maxY { maxY = cy }
                        let neighbors = [(cx - 1, cy), (cx + 1, cy), (cx, cy - 1), (cx, cy + 1)]
                        for (nx, ny) in neighbors where nx >= 0 && nx < w && ny >= 0 && ny < h {
                            let ni = ny * w + nx
                            if binary[ni] == 1 && visited[ni] == 0 {
                                visited[ni] = 1
                                stack.append((nx, ny))
                            }
                        }
                    }

                    let bw = maxX - minX + 1
                    let bh = maxY - minY + 1
                    let hFrac = Double(bh) / Double(h)
                    let aspect = Double(bw) / Double(max(1, bh))
                    let touchesEdge = (minX <= 1 || maxX >= w - 2 || minY <= 1 || maxY >= h - 2)
                    let fillRatio = Double(cnt) / Double(max(1, bw * bh))
                    let validStandardBlob = (aspect >= 0.24 && aspect <= 1.32 && fillRatio >= 0.24 && cnt >= 45)
                    let validNarrowOne = (aspect >= 0.20 && aspect < 0.24 && fillRatio >= 0.36 && cnt >= 50)
                    if !touchesEdge && hFrac >= 0.16 && hFrac <= 0.74 && (validStandardBlob || validNarrowOne) {
                        blobs.append(Blob(minX: minX, maxX: maxX, minY: minY, maxY: maxY, count: cnt))
                    }
                }
            }

            guard !blobs.isEmpty else { continue }
            // Rank blobs by pixel area × center proximity so bold central digits beat thin edge shadows
            blobs.sort { a, b in
                let aCx = Double(a.minX + a.maxX) * 0.5 / Double(w)
                let bCx = Double(b.minX + b.maxX) * 0.5 / Double(w)
                let aScore = Double(a.count) * (1.25 - abs(aCx - 0.5))
                let bScore = Double(b.count) * (1.25 - abs(bCx - 0.5))
                return aScore > bScore
            }

            for primary in blobs.prefix(2) {
                var group = [primary]
                for other in blobs where other.minX != primary.minX || other.minY != primary.minY {
                    let sameH = abs(other.bh - primary.bh) <= Int(Double(primary.bh) * 0.30)
                    let sameRow = abs((other.minY + other.maxY) - (primary.minY + primary.maxY)) <= primary.bh / 2
                    let closeX = (other.minX - primary.maxX <= primary.bh) && (primary.minX - other.maxX <= primary.bh)
                    if sameH && sameRow && closeX {
                        group.append(other)
                    }
                }

                let uMinX = max(0, group.map(\.minX).min()! - 3)
                let uMaxX = min(w - 1, group.map(\.maxX).max()! + 3)
                let uMinY = max(0, group.map(\.minY).min()! - 3)
                let uMaxY = min(h - 1, group.map(\.maxY).max()! + 3)
                let uW = uMaxX - uMinX + 1
                let uH = uMaxY - uMinY + 1
                let groupAspect = Double(uW) / Double(max(1, uH))

                // Smooth anti-aliased grayscale normalized to black-ink on pure-white background
                // (preserves loops inside 9, 8, 6, 3 instead of breaking them with 1-bit thresholding!)
                var grayPatch = [UInt8](repeating: 255, count: uW * uH)
                let bgRef = Double(medLuma)
                let inkRef = darkInk
                    ? max(0.0, bgRef - Double(delta) * 1.45)
                    : min(255.0, bgRef + Double(delta) * 1.45)
                let denom = max(12.0, abs(bgRef - inkRef))

                for y in uMinY...uMaxY {
                    for x in uMinX...uMaxX {
                        let l = Double(lumas[y * w + x])
                        let strength = darkInk ? (bgRef - l) / denom : (l - bgRef) / denom
                        let clamped = min(max((strength - 0.15) / 0.70, 0.0), 1.0)
                        grayPatch[(y - uMinY) * uW + (x - uMinX)] = UInt8(min(max(Int(((1.0 - clamped) * 255.0).rounded()), 0), 255))
                    }
                }

                let grayCS = CGColorSpaceCreateDeviceGray()
                guard let digitProvider = CGDataProvider(data: Data(grayPatch) as CFData),
                      let digitCG = CGImage(
                        width: uW,
                        height: uH,
                        bitsPerComponent: 8,
                        bitsPerPixel: 8,
                        bytesPerRow: uW,
                        space: grayCS,
                        bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                        provider: digitProvider,
                        decode: nil,
                        shouldInterpolate: true,
                        intent: .defaultIntent
                      ) else {
                    continue
                }

                let targetH: CGFloat = 120
                let drawW = CGFloat(uW) * (targetH / CGFloat(max(1, uH)))
                let cardW = Int((drawW + 340).rounded())
                let cardH = 260
                guard let outCtx = CGContext(
                    data: nil,
                    width: cardW,
                    height: cardH,
                    bitsPerComponent: 8,
                    bytesPerRow: cardW * 4,
                    space: cs,
                    bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
                ) else {
                    continue
                }

                outCtx.setFillColor(CGColor(colorSpace: cs, components: [1, 1, 1, 1])!)
                outCtx.fill(CGRect(x: 0, y: 0, width: cardW, height: cardH))

                let font = CTFontCreateWithName("HelveticaNeue-Bold" as CFString, targetH * 0.92, nil)
                let attrs: [CFString: Any] = [
                    kCTFontAttributeName: font,
                    kCTForegroundColorAttributeName: CGColor(colorSpace: cs, components: [0, 0, 0, 1])!
                ]
                let line = CTLineCreateWithAttributedString(CFAttributedStringCreate(nil, "NO." as CFString, attrs as CFDictionary)!)
                let b = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
                let digitY = (CGFloat(cardH) - targetH) * 0.5
                let startX: CGFloat = 45
                outCtx.textPosition = CGPoint(x: startX - b.origin.x, y: digitY + (targetH - b.height) * 0.5 - b.origin.y)
                CTLineDraw(line, outCtx)
                outCtx.interpolationQuality = .high
                outCtx.draw(digitCG, in: CGRect(x: startX + b.width + 18, y: digitY, width: drawW, height: targetH))

                guard let cardImage = outCtx.makeImage() else { continue }

                let req = VNRecognizeTextRequest()
                req.recognitionLevel = .accurate
                req.usesLanguageCorrection = false
                req.automaticallyDetectsLanguage = false
                req.recognitionLanguages = ["en-US"]
                req.minimumTextHeight = 0.0

                let handler = VNImageRequestHandler(cgImage: cardImage, orientation: .up, options: [:])
                guard (try? handler.perform([req])) != nil,
                      let observations = req.results else {
                    continue
                }

                for obs in observations {
                    for cand in obs.topCandidates(2) {
                        let text = cand.string.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
                        // Strictly require our synthetic "NO." / "NO" prefix followed immediately by pure ASCII digits
                        let suffix: String?
                        if text.hasPrefix("NO.") {
                            suffix = String(text.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                        } else if text.hasPrefix("NO ") {
                            suffix = String(text.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                        } else if text.hasPrefix("NO") && text.count <= 4 {
                            suffix = String(text.dropFirst(2))
                        } else {
                            suffix = nil
                        }

                        guard let rawDigits = suffix,
                              let normalized = JerseyNumberParser.normalizeStrictDigits(rawDigits) else {
                            continue
                        }
                        // Reject ultra-thin vertical jersey seams/reflections misread as "1",
                        // while still allowing crisp narrow block "1"s with solid ink fill.
                        let primaryFillRatio = Double(primary.count) / Double(max(1, primary.bw * primary.bh))
                        if normalized == "1" && (groupAspect < 0.22 || (groupAspect < 0.30 && primaryFillRatio < 0.34)) {
                            continue
                        }
                        if !rosterFilter.isEmpty && !rosterFilter.contains(normalized) {
                            continue
                        }

                        let blobLocalX = 0.05 + (Double(uMinX) / Double(w)) * 0.90
                        let blobLocalY = 0.12 + (Double(uMinY) / Double(h)) * 0.68
                        let blobLocalW = (Double(uW) / Double(w)) * 0.90
                        let blobLocalH = (Double(uH) / Double(h)) * 0.68

                        let fullTextBox = NormalizedRect(
                            x: torsoBox.x + blobLocalX * torsoBox.width,
                            y: torsoBox.y + blobLocalY * torsoBox.height,
                            width: blobLocalW * torsoBox.width,
                            height: blobLocalH * torsoBox.height
                        )

                        return TorsoOCRMatch(
                            number: normalized,
                            confidence: min(0.86, Double(cand.confidence) * 0.86),
                            textBoxInFullImage: fullTextBox,
                            source: .anchoredDigitBlob
                        )
                    }
                }
            }
        }

        return nil
    }

    // MARK: - Jersey Fabric Color Sampling, Sharpness, Deduplication & Ranking Helpers

    /// Samples the dominant jersey fabric sRGB color from a tight ring strictly OUTSIDE `textBox`
    /// in `fullImage`—preventing wide 2-digit numbers (like `#10`) or black net mesh from skewing shirt color.
    internal func sampleDominantJerseyColor(
        in fullImage: CGImage,
        aroundTextBox textBox: NormalizedRect,
        fallbackTorso: CGImage
    ) -> JerseyColor? {
        // Expand around the recognized digit box so plenty of clean shirt fabric surrounds wide 1- or 2-digit numbers
        let padX = max(textBox.width * 1.05, textBox.height * 0.70)
        let padY = max(textBox.height * 0.75, textBox.width * 0.45)
        let ringX = max(0.0, textBox.x - padX)
        let ringY = max(0.0, textBox.y - padY)
        let ringMaxX = min(1.0, textBox.x + textBox.width + padX)
        let ringMaxY = min(1.0, textBox.y + textBox.height + padY)
        let ringRect = NormalizedRect(
            x: ringX,
            y: ringY,
            width: max(0.005, ringMaxX - ringX),
            height: max(0.005, ringMaxY - ringY)
        )
        let cropRect = ringRect.toPixelRect(imageWidth: fullImage.width, imageHeight: fullImage.height)
        let usingTextRing = (cropRect.width >= 10 && cropRect.height >= 10)
        let patch = (usingTextRing ? fullImage.cropping(to: cropRect) : nil) ?? fallbackTorso

        let sampleW = 48
        let sampleH = 48
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        var rgba = [UInt8](repeating: 0, count: sampleW * sampleH * 4)
        guard let ctx = CGContext(
            data: &rgba,
            width: sampleW,
            height: sampleH,
            bitsPerComponent: 8,
            bytesPerRow: sampleW * 4,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else {
            return nil
        }
        ctx.interpolationQuality = .low
        ctx.draw(patch, in: CGRect(x: 0, y: 0, width: sampleW, height: sampleH))

        // Map the exact `textBox` bounds (plus a 2px margin) inside the 48x48 patch so ZERO digit ink pixels are sampled
        let exclMinX: Int
        let exclMaxX: Int
        let exclMinY: Int
        let exclMaxY: Int
        if usingTextRing {
            let normMinX = (textBox.x - ringRect.x) / max(1e-6, ringRect.width)
            let normMaxX = (textBox.x + textBox.width - ringRect.x) / max(1e-6, ringRect.width)
            let normMinY = (textBox.y - ringRect.y) / max(1e-6, ringRect.height)
            let normMaxY = (textBox.y + textBox.height - ringRect.y) / max(1e-6, ringRect.height)
            exclMinX = max(2, Int((normMinX * Double(sampleW)).rounded(.down)) - 2)
            exclMaxX = min(sampleW - 2, Int((normMaxX * Double(sampleW)).rounded(.up)) + 2)
            exclMinY = max(2, Int((normMinY * Double(sampleH)).rounded(.down)) - 2)
            exclMaxY = min(sampleH - 2, Int((normMaxY * Double(sampleH)).rounded(.up)) + 2)
        } else {
            exclMinX = 14; exclMaxX = 34; exclMinY = 14; exclMaxY = 34
        }

        // Dominant quantized 3D RGB mode bucket on the pure fabric ring (resistant to net mesh & shadows)
        struct BucketAcc { var count = 0; var rSum = 0; var gSum = 0; var bSum = 0 }
        var buckets: [Int: BucketAcc] = [:]

        for y in 3..<(sampleH - 3) {
            for x in 3..<(sampleW - 3) {
                let inDigitBox = (x >= exclMinX && x < exclMaxX && y >= exclMinY && y < exclMaxY)
                if inDigitBox { continue }
                let i = (y * sampleW + x) * 4
                let r = Int(rgba[i])
                let g = Int(rgba[i + 1])
                let b = Int(rgba[i + 2])
                let key = ((r >> 4) << 8) | ((g >> 4) << 4) | (b >> 4)
                var acc = buckets[key] ?? BucketAcc()
                acc.count += 1
                acc.rSum += r
                acc.gSum += g
                acc.bSum += b
                buckets[key] = acc
            }
        }
        guard let dominant = buckets.values.max(by: { $0.count < $1.count }), dominant.count > 0 else {
            return nil
        }
        return JerseyColor(
            red: UInt8(min(255, max(0, dominant.rSum / dominant.count))),
            green: UInt8(min(255, max(0, dominant.gSum / dominant.count))),
            blue: UInt8(min(255, max(0, dominant.bSum / dominant.count)))
        )
    }

    internal func computeSharpnessScore(of image: CGImage) -> Double {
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

    internal func primaryRankScore(_ detection: JerseyDetection) -> Double {
        let boxArea = detection.personBox?.area ?? detection.torsoBox?.area ?? 0.01
        let areaScore = min(1.0, sqrt(boxArea) * 2.2)
        // Prioritize optical sharpness so in-focus action subjects beat large blurry foreground passers-by
        return detection.sharpnessScore * 0.55 + areaScore * 0.30 + detection.confidence * 0.15
    }

    internal func deduplicateDetections(_ detections: [JerseyDetection]) -> [JerseyDetection] {
        let sorted = detections.sorted { $0.confidence > $1.confidence }
        var kept: [JerseyDetection] = []

        for candidate in sorted {
            let isDuplicate = kept.contains { existing in
                // Exact same physical jersey digits detected by two overlapping torso candidates -> keep higher confidence!
                if let a = candidate.textBox, let b = existing.textBox, a.iou(with: b) > 0.25 {
                    return true
                }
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

    /// Samples the dominant jersey fabric color from the center of a torso crop when OCR did not
    /// locate a digit box (used by `BurstSyncEngine` to confirm same-team identity across burst frames).
    internal func sampleTorsoFabricColor(from torso: CGImage) -> JerseyColor? {
        let sampleW = 40
        let sampleH = 40
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        var rgba = [UInt8](repeating: 0, count: sampleW * sampleH * 4)
        guard let ctx = CGContext(
            data: &rgba,
            width: sampleW,
            height: sampleH,
            bitsPerComponent: 8,
            bytesPerRow: sampleW * 4,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else {
            return nil
        }
        ctx.interpolationQuality = .low
        ctx.draw(torso, in: CGRect(x: 0, y: 0, width: sampleW, height: sampleH))

        struct BucketAcc { var count = 0; var rSum = 0; var gSum = 0; var bSum = 0 }
        var buckets: [Int: BucketAcc] = [:]

        // Focus on the central 55% of the torso where jersey fabric dominates
        for y in 8..<(sampleH - 8) {
            for x in 8..<(sampleW - 8) {
                let i = (y * sampleW + x) * 4
                let r = Int(rgba[i])
                let g = Int(rgba[i + 1])
                let b = Int(rgba[i + 2])
                let key = ((r >> 4) << 8) | ((g >> 4) << 4) | (b >> 4)
                var acc = buckets[key] ?? BucketAcc()
                acc.count += 1
                acc.rSum += r
                acc.gSum += g
                acc.bSum += b
                buckets[key] = acc
            }
        }
        guard let dominant = buckets.values.max(by: { $0.count < $1.count }), dominant.count > 0 else {
            return nil
        }
        return JerseyColor(
            red: UInt8(min(255, max(0, dominant.rSum / dominant.count))),
            green: UInt8(min(255, max(0, dominant.gSum / dominant.count))),
            blue: UInt8(min(255, max(0, dominant.bSum / dominant.count)))
        )
    }

    // MARK: - Upright Image Decoding

    private func decodeUprightCGImage(at url: URL, maxLongEdge: Int? = nil) throws -> (image: CGImage, captureDate: Date?) {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            throw TagTeamError.unreadableImage(url)
        }
        let props = (CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]) ?? [:]
        let captureDate = extractCaptureDate(from: props)
        let rawW = (props[kCGImagePropertyPixelWidth] as? Int) ?? 0
        let rawH = (props[kCGImagePropertyPixelHeight] as? Int) ?? 0

        // Fast hardware-accelerated subsampled JPEG decode + automatic EXIF orientation transform
        if let maxEdge = maxLongEdge, max(rawW, rawH) > maxEdge {
            let thumbOptions: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxEdge,
                kCGImageSourceShouldCache: false,
                kCGImageSourceShouldCacheImmediately: false
            ]
            if let fastThumb = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary) {
                return (fastThumb, captureDate)
            }
        }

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
            return (decoded, captureDate)
        }

        return (applyOrientation(cgOrientation, to: decoded) ?? decoded, captureDate)
    }

    /// Parses EXIF `DateTimeOriginal` (plus `SubsecTimeOriginal` for 10–30fps burst precision).
    internal func extractCaptureDate(from props: [CFString: Any]) -> Date? {
        let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any]
        let tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any]

        let rawDateString = (exif?[kCGImagePropertyExifDateTimeOriginal] as? String)
            ?? (exif?[kCGImagePropertyExifDateTimeDigitized] as? String)
            ?? (tiff?[kCGImagePropertyTIFFDateTime] as? String)

        guard let dateStr = rawDateString?.trimmingCharacters(in: .whitespacesAndNewlines),
              !dateStr.isEmpty else {
            return nil
        }

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy:MM:dd HH:mm:ss"

        guard var parsed = formatter.date(from: dateStr) else {
            return nil
        }

        if let subsecRaw = (exif?[kCGImagePropertyExifSubsecTimeOriginal] as? String)
            ?? (exif?[kCGImagePropertyExifSubsecTimeDigitized] as? String) {
            let digits = subsecRaw.filter(\.isNumber)
            if !digits.isEmpty, let subVal = Double(digits) {
                let fraction = subVal / pow(10.0, Double(digits.count))
                parsed = parsed.addingTimeInterval(fraction)
            }
        }

        return parsed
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
