#!/usr/bin/env swift
import Foundation

// Local accuracy regression benchmark for TagTeam.
// Usage:
//   swift scripts/benchmark-accuracy.swift <photo-folder> <ground-truth.json> [extra tagteam flags...]
//
// Example ground-truth.json (kept locally — never commit real athlete photos to a public repo):
//   {
//     "IMG_0001.jpg": ["4"],
//     "IMG_0002.jpg": ["1", "7"],
//     "IMG_0003.jpg": []
//   }

struct CLIResult: Decodable {
    struct Det: Decodable { let number: String; let source: String }
    let sourceURL: URL
    let detections: [Det]
}

let args = Array(CommandLine.arguments.dropFirst())
guard args.count >= 2 else {
    fputs("""
    Usage: swift scripts/benchmark-accuracy.swift <photo-folder> <ground-truth.json> [tagteam flags...]
    Example:
      swift scripts/benchmark-accuracy.swift ~/Photos/Tournament ./truth.json --team-color "#41617A"
    \n
    """, stderr)
    exit(2)
}

let folderPath = NSString(string: args[0]).expandingTildeInPath
let truthPath = NSString(string: args[1]).expandingTildeInPath
let extraFlags = Array(args.dropFirst(2))

let scriptDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
let repoRoot = scriptDir.deletingLastPathComponent()
let candidateBinaries = [
    repoRoot.appendingPathComponent("dist/tagteam").path,
    repoRoot.appendingPathComponent(".build/release/tagteam").path,
    "/opt/homebrew/bin/tagteam"
]
guard let cliPath = candidateBinaries.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
    fputs("Error: Could not find compiled `tagteam` binary. Run `./scripts/build-app.sh` first.\n", stderr)
    exit(1)
}

let truthData = try Data(contentsOf: URL(fileURLWithPath: truthPath))
let truthMap = try JSONDecoder().decode([String: [String]].self, from: truthData)

let proc = Process()
proc.executableURL = URL(fileURLWithPath: cliPath)
proc.arguments = [folderPath, "--dry-run", "--json"] + extraFlags
let outPipe = Pipe()
proc.standardOutput = outPipe
try proc.run()
let jsonData = outPipe.fileHandleForReading.readDataToEndOfFile()
proc.waitUntilExit()

guard proc.terminationStatus == 0 else {
    fputs("Error: `tagteam` exited with status \(proc.terminationStatus)\n", stderr)
    exit(proc.terminationStatus)
}

let results = try JSONDecoder().decode([CLIResult].self, from: jsonData)
let predictedByName = Dictionary(uniqueKeysWithValues: results.map {
    ($0.sourceURL.lastPathComponent, Set($0.detections.map(\.number)))
})

var tp = 0
var fp = 0
var fn = 0
var exactPhotoMatches = 0
var evaluatedPhotos = 0

print("TagTeam Accuracy Benchmark (\(truthMap.count) labeled photos)")
print("------------------------------------------------------------------------")
for name in truthMap.keys.sorted(by: { $0.localizedStandardCompare($1) == .orderedAscending }) {
    guard let pred = predictedByName[name] else {
        print("  MISSING FILE: \(name)")
        continue
    }
    evaluatedPhotos += 1
    let expected = Set(truthMap[name] ?? [])
    let hits = expected.intersection(pred)
    let missed = expected.subtracting(pred)
    let extras = pred.subtracting(expected)

    tp += hits.count
    fn += missed.count
    fp += extras.count
    if pred == expected {
        exactPhotoMatches += 1
    } else {
        let expStr = expected.sorted().joined(separator: ",")
        let predStr = pred.sorted().joined(separator: ",")
        print("  DIFF  \(name): expected [\(expStr)] · got [\(predStr)]")
    }
}

let precision = (tp + fp) > 0 ? Double(tp) / Double(tp + fp) * 100.0 : 100.0
let recall = (tp + fn) > 0 ? Double(tp) / Double(tp + fn) * 100.0 : 100.0
let f1 = (precision + recall) > 0 ? (2.0 * precision * recall) / (precision + recall) : 0.0
let exactPct = evaluatedPhotos > 0 ? Double(exactPhotoMatches) / Double(evaluatedPhotos) * 100.0 : 0.0

print("------------------------------------------------------------------------")
print(String(format: "Exact Photo Match : %d/%d (%.1f%%)", exactPhotoMatches, evaluatedPhotos, exactPct))
print(String(format: "Number Precision  : %.1f%% (%d TP, %d FP)", precision, tp, fp))
print(String(format: "Number Recall     : %.1f%% (%d TP, %d FN)", recall, tp, fn))
print(String(format: "F1 Score          : %.1f%%", f1))
