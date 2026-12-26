import Foundation

/// Deterministic, zero-AI sports burst propagation engine.
///
/// Groups consecutive photos shot within `burstWindowSeconds` (using EXIF `DateTimeOriginal`
/// timestamps with sub-second precision) and bidirectionally propagates confirmed jersey numbers
/// onto overlapping `UnidentifiedPlayer` torsos whose sampled jersey color matches.
public enum BurstSyncEngine {
    /// Propagates confirmed jersey numbers across burst sequences without mutating direct OCR detections.
    public static func synchronize(
        results: [PhotoAnalysisResult],
        burstWindowSeconds: Double = 1.8,
        maxAnchorGapSeconds: Double = 3.5,
        colorMatchTolerance: Double = 25.0
    ) -> [PhotoAnalysisResult] {
        guard results.count >= 2 else { return results }

        // Keep original ordering via index lookup while processing chronologically by EXIF captureDate
        let indexedWithDate: [(originalIndex: Int, date: Date)] = results.enumerated().compactMap { idx, res in
            guard let date = res.captureDate else { return nil }
            return (idx, date)
        }.sorted { lhs, rhs in
            if lhs.date != rhs.date {
                return lhs.date < rhs.date
            }
            return results[lhs.originalIndex].sourceURL.lastPathComponent
                .localizedStandardCompare(results[rhs.originalIndex].sourceURL.lastPathComponent) == .orderedAscending
        }

        guard indexedWithDate.count >= 2 else { return results }

        // Partition into contiguous burst sequences where adjacent frames are <= burstWindowSeconds apart
        var bursts: [[(originalIndex: Int, date: Date)]] = []
        var currentBurst: [(originalIndex: Int, date: Date)] = [indexedWithDate[0]]

        for item in indexedWithDate.dropFirst() {
            if let prev = currentBurst.last,
               item.date.timeIntervalSince(prev.date) <= burstWindowSeconds {
                currentBurst.append(item)
            } else {
                if currentBurst.count >= 2 {
                    bursts.append(currentBurst)
                }
                currentBurst = [item]
            }
        }
        if currentBurst.count >= 2 {
            bursts.append(currentBurst)
        }

        guard !bursts.isEmpty else { return results }

        var updated = results

        for burst in bursts {
            // Track anchor timestamps for each propagated detection so a chain never drifts beyond `maxAnchorGapSeconds`
            var anchorDates: [Int: [UUID: Date]] = [:]
            for item in burst {
                var map: [UUID: Date] = [:]
                for det in updated[item.originalIndex].detections {
                    map[det.id] = item.date
                }
                anchorDates[item.originalIndex] = map
            }

            // Forward pass (0 -> count - 1), then backward pass (count - 1 -> 0)
            let forwardPairs = (0..<(burst.count - 1)).map { ($0, $0 + 1) }
            let backwardPairs = stride(from: burst.count - 1, through: 1, by: -1).map { ($0, $0 - 1) }

            for (srcPos, dstPos) in (forwardPairs + backwardPairs) {
                let srcItem = burst[srcPos]
                let dstItem = burst[dstPos]
                let srcRes = updated[srcItem.originalIndex]
                var dstRes = updated[dstItem.originalIndex]

                guard !srcRes.detections.isEmpty, !dstRes.unidentifiedPlayers.isEmpty else {
                    continue
                }

                var consumedUnidentifiedIndices: Set<Int> = []
                var dstModified = false

                for srcDet in srcRes.detections {
                    // Skip manual tags without bounding boxes
                    guard let srcPersonBox = srcDet.personBox ?? srcDet.torsoBox else { continue }
                    let srcTorsoBox = srcDet.torsoBox ?? srcPersonBox

                    // Never propagate further than `maxAnchorGapSeconds` away from the original OCR anchor frame
                    let anchorDate = anchorDates[srcItem.originalIndex]?[srcDet.id] ?? srcItem.date
                    if abs(dstItem.date.timeIntervalSince(anchorDate)) > maxAnchorGapSeconds {
                        continue
                    }

                    // Skip if destination frame already detected this exact jersey number
                    if dstRes.detections.contains(where: { $0.number == srcDet.number }) {
                        continue
                    }

                    // Find the best spatially + color-matching unidentified player in the adjacent burst frame
                    var bestIdx: Int?
                    var bestScore = -1.0

                    for (uIdx, candidate) in dstRes.unidentifiedPlayers.enumerated() where !consumedUnidentifiedIndices.contains(uIdx) {
                        // Don't attach to a torso that already overlaps an existing detection on dstFrame
                        let alreadyOccupied = dstRes.detections.contains { existing in
                            if let eb = existing.torsoBox, eb.iou(with: candidate.torsoBox) > 0.35 {
                                return true
                            }
                            if let ep = existing.personBox, ep.iou(with: candidate.personBox) > 0.45 {
                                return true
                            }
                            return false
                        }
                        if alreadyOccupied { continue }

                        // Strict jersey color agreement prevents bleeding across opponents crossing behind
                        if let c1 = srcDet.jerseyColor, let c2 = candidate.jerseyColor {
                            if c1.gymDistance(to: c2) > colorMatchTolerance {
                                continue
                            }
                        }

                        let personIoU = srcPersonBox.iou(with: candidate.personBox)
                        let torsoIoU = srcTorsoBox.iou(with: candidate.torsoBox)
                        let centerDist = hypot(
                            srcTorsoBox.centerX - candidate.torsoBox.centerX,
                            srcTorsoBox.centerY - candidate.torsoBox.centerY
                        )
                        let heightRatio = candidate.personBox.height / max(0.01, srcPersonBox.height)
                        let similarScale = (heightRatio >= 0.55 && heightRatio <= 1.80)

                        let spatiallyMatched = (personIoU >= 0.28)
                            || (torsoIoU >= 0.20)
                            || (centerDist <= 0.14 && similarScale)

                        guard spatiallyMatched else { continue }

                        let score = max(personIoU, torsoIoU) + max(0.0, 0.20 - centerDist)
                        if score > bestScore {
                            bestScore = score
                            bestIdx = uIdx
                        }
                    }

                    if let matchIdx = bestIdx {
                        consumedUnidentifiedIndices.insert(matchIdx)
                        let u = dstRes.unidentifiedPlayers[matchIdx]
                        let propagated = JerseyDetection(
                            number: srcDet.number,
                            confidence: max(0.50, min(0.92, srcDet.confidence * 0.92)),
                            personBox: u.personBox,
                            torsoBox: u.torsoBox,
                            textBox: nil,
                            jerseyColor: u.jerseyColor ?? srcDet.jerseyColor,
                            sharpnessScore: u.sharpnessScore,
                            isPrimarySubject: false,
                            source: .burstPropagated
                        )
                        dstRes.detections.append(propagated)
                        anchorDates[dstItem.originalIndex, default: [:]][propagated.id] = anchorDate
                        dstModified = true
                    }
                }

                if dstModified {
                    // Remove matched players from unidentifiedPlayers & re-rank primary subject
                    dstRes.unidentifiedPlayers = dstRes.unidentifiedPlayers.enumerated()
                        .filter { !consumedUnidentifiedIndices.contains($0.offset) }
                        .map(\.element)

                    for i in dstRes.detections.indices {
                        dstRes.detections[i].isPrimarySubject = false
                    }
                    if let bestPrimaryIdx = dstRes.detections.indices.max(by: { lhsIdx, rhsIdx in
                        let a = dstRes.detections[lhsIdx]
                        let b = dstRes.detections[rhsIdx]
                        let aScore = a.sharpnessScore * 0.55 + min(1.0, sqrt(a.personBox?.area ?? 0.01) * 2.2) * 0.30 + a.confidence * 0.15
                        let bScore = b.sharpnessScore * 0.55 + min(1.0, sqrt(b.personBox?.area ?? 0.01) * 2.2) * 0.30 + b.confidence * 0.15
                        return aScore < bScore
                    }) {
                        dstRes.detections[bestPrimaryIdx].isPrimarySubject = true
                    }

                    dstRes.detections.sort { lhs, rhs in
                        if lhs.isPrimarySubject != rhs.isPrimarySubject {
                            return lhs.isPrimarySubject
                        }
                        return JerseyNumberParser.compareNumbers(lhs.number, rhs.number)
                    }
                    updated[dstItem.originalIndex] = dstRes
                }
            }
        }

        return updated
    }
}
