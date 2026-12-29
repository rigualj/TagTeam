import SwiftUI
import TagTeamCore
import UniformTypeIdentifiers

struct ContentView: View {
    @Bindable var viewModel: TagTeamViewModel

    var body: some View {
        HSplitView {
            sidebarControls
                .frame(minWidth: 315, idealWidth: 340, maxWidth: 390)

            mainDarkroomStage
                .frame(minWidth: 540, maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(minWidth: 900, minHeight: 640)
        .onDrop(of: [UTType.fileURL], isTargeted: $viewModel.isDropTargeted) { providers in
            handleDrop(providers: providers)
        }
        .overlay {
            if viewModel.isDropTargeted {
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 3, dash: [8, 6]))
                    .background(Color.accentColor.opacity(0.08))
                    .padding(10)
                    .allowsHitTesting(false)
            }
        }
    }

    // MARK: - Sidebar Controls

    private var sidebarControls: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    sourceSection
                    Divider()
                    detectionSection
                    Divider()
                    sortingAndMetadataSection
                }
                .padding(16)
            }

            Divider()
            actionFooter
                .padding(14)
                .background(.ultraThinMaterial)
        }
    }

    private var sourceSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Sports Photo Folder", systemImage: "folder")
                .font(.headline)

            if let folder = viewModel.inputFolder {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(folder.lastPathComponent)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer()
                        Text("\(viewModel.imageURLs.count) photos")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }

                    if viewModel.isAnalyzing {
                        HStack(spacing: 6) {
                            ProgressView()
                                .controlSize(.mini)
                            Text("Scanning \(viewModel.analyzeCompleted)/\(max(1, viewModel.analyzeTotal)) · \(viewModel.matchedPhotoCount) matched")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.teal)
                        }
                    } else if viewModel.hasAnalyzedCurrentFolder {
                        Text("\(viewModel.matchedPhotoCount) matched · \(viewModel.filteredOutPhotoCount) filtered · \(viewModel.undetectedPhotoCount) undetected")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        Text("Output → ./\(viewModel.currentConfig.sanitizedFolderPrefix)<number>/")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(10)
                .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))

                HStack(spacing: 6) {
                    Button("Change Folder…") {
                        viewModel.openFolderPicker()
                    }
                    .controlSize(.small)

                    Button("Re-Analyze") {
                        viewModel.startAnalysis()
                    }
                    .controlSize(.small)
                    .disabled(viewModel.imageURLs.isEmpty || viewModel.isAnalyzing || viewModel.isSorting)

                    if viewModel.hasAnalyzedCurrentFolder {
                        Button("Log") {
                            viewModel.openLatestLog()
                        }
                        .controlSize(.small)
                        .help("Open ~/Library/Logs/TagTeam/latest.log")
                    }
                }
            } else {
                Button {
                    viewModel.openFolderPicker()
                } label: {
                    HStack {
                        Image(systemName: "folder.badge.plus")
                        Text("Choose Photo Folder…")
                    }
                    .frame(maxWidth: .infinity)
                }
                .controlSize(.large)
            }
        }
    }

    private var detectionSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Jersey Detection (Local Vision)", systemImage: "number.square")
                .font(.headline)

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Team Roster Filter (Optional)")
                        .font(.subheadline)
                    Spacer()
                    if viewModel.parsedRosterCount > 0 {
                        Text("\(viewModel.parsedRosterCount) numbers")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.teal)
                    }
                }
                TextField("e.g. 2, 4, 7, 11, 12, 15, 22", text: $viewModel.rosterText)
                    .textFieldStyle(.roundedBorder)
                    .font(.subheadline.monospaced())
                Text("Leave empty for any jersey (0–99), or enter your roster to filter live (no re-scan needed).")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            // Multi-Day Team + Libero Jersey Color Filter (instant live filtering!)
            VStack(alignment: .leading, spacing: 8) {
                Toggle(isOn: $viewModel.teamColorFilterEnabled) {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text("Filter by Team Jersey Colors")
                                .font(.subheadline.weight(.semibold))
                            if viewModel.teamColorFilterEnabled {
                                Text("\(viewModel.teamColors.count)")
                                    .font(.caption2.weight(.semibold).monospacedDigit())
                                    .foregroundStyle(.teal)
                            }
                        }
                        Text("Ignore opposing teams across multi-day jerseys & liberos")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                .toggleStyle(.switch)

                if viewModel.teamColorFilterEnabled {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(Array(viewModel.teamColors.enumerated()), id: \.offset) { index, jc in
                            HStack(spacing: 6) {
                                Text(index == 0 ? "Jersey 1" : "Jersey \(index + 1)")
                                    .font(.caption)
                                Spacer()
                                Text(jc.hexString)
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                                ColorPicker("", selection: viewModel.bindingForTeamColor(at: index), supportsOpacity: false)
                                    .labelsHidden()
                                if viewModel.teamColors.count > 1 {
                                    Button {
                                        viewModel.removeTeamColor(at: index)
                                    } label: {
                                        Image(systemName: "minus.circle.fill")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    .buttonStyle(.plain)
                                    .help("Remove Jersey \(index + 1)")
                                }
                            }
                        }

                        if viewModel.teamColors.count < 6 {
                            Button {
                                viewModel.addBlankTeamColor()
                            } label: {
                                Label("Add Jersey / Libero Color", systemImage: "plus.circle")
                                    .font(.caption)
                            }
                            .buttonStyle(.link)
                        }
                    }

                    VStack(alignment: .leading, spacing: 3) {
                        HStack {
                            Text("Color Tolerance")
                                .font(.caption)
                            Spacer()
                            Text(viewModel.colorToleranceLabel)
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        Slider(value: $viewModel.jerseyColorTolerance, in: 14...46, step: 1)
                    }
                }

                Text("Tip: Click any detected or filtered jersey chip below the photo to add its color in 1 click.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .padding(10)
            .background(
                viewModel.teamColorFilterEnabled
                    ? Color.teal.opacity(0.10)
                    : Color.primary.opacity(0.04),
                in: RoundedRectangle(cornerRadius: 8)
            )

            // Burst Sequence Sync (instant live toggle across EXIF-grouped burst frames!)
            VStack(alignment: .leading, spacing: 6) {
                Toggle(isOn: $viewModel.burstSyncEnabled) {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text("Sync Across Burst Captures")
                                .font(.subheadline.weight(.semibold))
                            if viewModel.burstSyncedDetectionCount > 0 {
                                Text("+\(viewModel.burstSyncedDetectionCount) ↻")
                                    .font(.caption2.weight(.semibold).monospacedDigit())
                                    .foregroundStyle(.teal)
                            }
                        }
                        Text("Bridges overlapping players across rapid burst frames (updates live)")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                .toggleStyle(.switch)
            }
            .padding(10)
            .background(
                viewModel.burstSyncEnabled
                    ? Color.teal.opacity(0.08)
                    : Color.primary.opacity(0.04),
                in: RoundedRectangle(cornerRadius: 8)
            )

            VStack(alignment: .leading, spacing: 4) {
                Text("Multi-Player Shots")
                    .font(.subheadline)
                Picker("Multi-Player Policy", selection: $viewModel.multiPlayerPolicy) {
                    ForEach(MultiPlayerPolicy.allCases) { policy in
                        Text(policy.displayName).tag(policy)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                Text(viewModel.multiPlayerPolicy == .allDetectedPlayers
                     ? "Copies/clones multi-player shots into every detected player's folder."
                     : "Routes each photo only to the largest, sharpest detected player.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Confidence Threshold")
                        .font(.caption)
                    Spacer()
                    Text("\(Int(round(viewModel.minConfidence * 100)))%")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Slider(value: $viewModel.minConfidence, in: 0.25...0.85, step: 0.05)
            }

            DisclosureGroup("Detection Tuning") {
                VStack(alignment: .leading, spacing: 8) {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack {
                            Text("Ignore Distant Players (< Height)")
                            Spacer()
                            Text("\(Int(round(viewModel.minPlayerHeightFraction * 100)))%")
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                        Slider(value: $viewModel.minPlayerHeightFraction, in: 0.05...0.30, step: 0.01)
                    }

                    VStack(alignment: .leading, spacing: 3) {
                        HStack {
                            Text("Ignore Blurry Players (Min Focus)")
                            Spacer()
                            Text(viewModel.minSharpness <= 0.005 ? "Off" : "\(Int(round(viewModel.minSharpness * 100)))%")
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                        Slider(value: $viewModel.minSharpness, in: 0.0...0.45, step: 0.03)
                    }

                    VStack(alignment: .leading, spacing: 3) {
                        HStack {
                            Text("Burst Sync Window")
                            Spacer()
                            Text(String(format: "%.1fs", viewModel.burstWindowSeconds))
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                        Slider(value: $viewModel.burstWindowSeconds, in: 0.4...4.0, step: 0.2)
                            .disabled(!viewModel.burstSyncEnabled)
                    }

                    Toggle("Fast hardware decode (3200px, 3× faster)", isOn: $viewModel.fastDecodeEnabled)
                    Toggle("Contrast-enhanced 2nd pass (nets / dark jerseys)", isOn: $viewModel.enableEnhancedSecondPass)
                    Toggle("Show player detection boxes in preview", isOn: $viewModel.showBoundingBoxes)
                    Toggle("Show torso crop boxes in preview", isOn: $viewModel.showTorsoBoxes)
                    Toggle("Include PNG, TIFF, and HEIC files", isOn: $viewModel.includeAllImageFormats)
                }
                .font(.caption)
                .padding(.top, 6)
            }
            .font(.subheadline)
        }
    }

    private var sortingAndMetadataSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Folders & Metadata", systemImage: "tag")
                .font(.headline)

            HStack {
                Text("Folder Prefix")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                TextField("jersey_", text: $viewModel.folderPrefix)
                    .textFieldStyle(.roundedBorder)
                    .font(.subheadline.monospaced())
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("File Action")
                    .font(.subheadline)
                Picker("File Action", selection: $viewModel.fileTransferMode) {
                    ForEach(FileTransferMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                Text(viewModel.fileTransferMode == .copyClone
                     ? "Safe default: originals remain untouched; extra multi-player copies use zero-space APFS clones."
                     : "Moves matched photos into jersey folders; undetected photos stay untouched in the root folder.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("EXIF / IPTC Tagging")
                    .font(.subheadline)
                Picker("Metadata Policy", selection: $viewModel.metadataPolicy) {
                    ForEach(MetadataTagPolicy.allCases) { policy in
                        Text(policy.displayName).tag(policy)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                Text("Injects jersey keywords (e.g. jersey_12, #12) without re-compressing JPEG pixels.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("Existing Files")
                    .font(.subheadline)
                Picker("Existing Files Policy", selection: $viewModel.conflictPolicy) {
                    ForEach(FileConflictPolicy.allCases) { policy in
                        Text(policy.displayName).tag(policy)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                Text(conflictPolicyHelpText)
                    .font(.caption2)
                    .foregroundStyle(viewModel.conflictPolicy == .overwrite ? .orange : .secondary)
            }

            Toggle("Also save tagteam_log.txt in photo folder", isOn: $viewModel.saveLogInPhotoFolder)
                .font(.caption)
                .help("Logs are always saved to ~/Library/Logs/TagTeam/latest.log; enable this to also drop a copy in the photo folder.")
        }
    }

    private var actionFooter: some View {
        VStack(alignment: .leading, spacing: 8) {
            if viewModel.isAnalyzing {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Scanning \(viewModel.analyzeCompleted)/\(viewModel.analyzeTotal)")
                            .font(.subheadline.weight(.medium).monospacedDigit())
                        Spacer()
                        Button("Cancel") {
                            viewModel.cancelAnalysis()
                        }
                        .controlSize(.small)
                    }
                    ProgressView(
                        value: Double(viewModel.analyzeCompleted),
                        total: Double(max(1, viewModel.analyzeTotal))
                    )
                    Text(viewModel.currentFileName)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            } else if viewModel.isSorting {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Sorting \(viewModel.sortCompleted)/\(viewModel.sortTotal)")
                            .font(.subheadline.weight(.medium).monospacedDigit())
                        Spacer()
                        Button("Cancel") {
                            viewModel.cancelSort()
                        }
                        .controlSize(.small)
                    }
                    ProgressView(
                        value: Double(viewModel.sortCompleted),
                        total: Double(max(1, viewModel.sortTotal))
                    )
                    Text(viewModel.currentFileName)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            } else if !viewModel.hasAnalyzedCurrentFolder {
                Button {
                    viewModel.startAnalysis()
                } label: {
                    HStack {
                        Image(systemName: "viewfinder")
                        Text(viewModel.imageURLs.isEmpty
                             ? "Analyze Folder"
                             : "Analyze \(viewModel.imageURLs.count) Photo\(viewModel.imageURLs.count == 1 ? "" : "s")")
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(viewModel.imageURLs.isEmpty)
            } else {
                Button {
                    viewModel.startSortAndTag()
                } label: {
                    HStack {
                        Image(systemName: "folder.badge.gearshape")
                        Text("Sort & Tag \(viewModel.matchedPhotoCount) Matched Photo\(viewModel.matchedPhotoCount == 1 ? "" : "s")")
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(viewModel.matchedPhotoCount == 0)

                Text("\(viewModel.jerseySummaryCounts.count) jersey folder\(viewModel.jerseySummaryCounts.count == 1 ? "" : "s") · \(viewModel.undetectedPhotoCount) undetected left intact")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
            }

            if let summary = viewModel.lastSortSummary {
                HStack(spacing: 8) {
                    Image(systemName: summary.failedCount == 0 ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .foregroundStyle(summary.failedCount == 0 ? .green : .orange)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(String(
                            format: "Sorted %d photo%@ (%d file%@) in %.2fs",
                            summary.sortedPhotoCount,
                            summary.sortedPhotoCount == 1 ? "" : "s",
                            summary.totalFilesWritten,
                            summary.totalFilesWritten == 1 ? "" : "s",
                            summary.totalDurationSeconds
                        ))
                        .font(.caption.weight(.medium))
                        Text(sortSummaryBreakdownText(summary))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Log") {
                        viewModel.openLatestLog()
                    }
                    .controlSize(.small)
                    .help("Open scan & sort log")
                    Button("Reveal") {
                        viewModel.revealOutputInFinder()
                    }
                    .controlSize(.small)
                }
                .padding(8)
                .background(Color.green.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
            }

            if let error = viewModel.errorMessage {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .lineLimit(3)
            }
        }
    }

    // MARK: - Main Darkroom Review Stage

    private var mainDarkroomStage: some View {
        VStack(spacing: 0) {
            if viewModel.imageURLs.isEmpty {
                emptyStage
            } else {
                filterBar
                Divider()
                if viewModel.isAnalyzing {
                    liveScanningBanner
                    Divider()
                }
                previewCanvas
                Divider()
                manualTagStrip
                Divider()
                filmstripBar
            }
        }
        .background(Color(nsColor: NSColor(calibratedWhite: 0.11, alpha: 1.0)))
    }

    private var emptyStage: some View {
        VStack(spacing: 16) {
            Image(systemName: "figure.volleyball")
                .font(.system(size: 54, weight: .light))
                .foregroundStyle(.teal)

            Text("Drop a Sports Shoot Folder Here")
                .font(.title2.weight(.semibold))
                .foregroundStyle(.white)

            Text("TagTeam runs 100% locally using Apple Vision to detect player torsos,\nread jersey numbers, sort photos into jersey_XX/ folders, and embed lossless IPTC/EXIF tags.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 500)

            Button {
                viewModel.openFolderPicker()
            } label: {
                Label("Choose Photo Folder…", systemImage: "folder")
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .padding(.top, 4)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(32)
    }

    private var filterBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                filterChip(mode: .all, count: viewModel.imageURLs.count, tint: .white)
                filterChip(mode: .matched, count: viewModel.matchedPhotoCount, tint: .green)
                if viewModel.filteredOutPhotoCount > 0 || viewModel.filterMode == .filteredOut {
                    filterChip(mode: .filteredOut, count: viewModel.filteredOutPhotoCount, tint: .purple)
                }
                filterChip(mode: .undetected, count: viewModel.undetectedPhotoCount, tint: .orange)

                if !viewModel.jerseySummaryCounts.isEmpty {
                    Divider()
                        .frame(height: 16)

                    ForEach(viewModel.jerseySummaryCounts, id: \.number) { entry in
                        filterChip(mode: .jersey(entry.number), count: entry.count, tint: .cyan)
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
        }
        .background(Color(nsColor: NSColor(calibratedWhite: 0.14, alpha: 1.0)))
    }

    private func filterChip(mode: PhotoFilterMode, count: Int, tint: Color) -> some View {
        let active = (viewModel.filterMode == mode)
        return Button {
            viewModel.setFilter(mode)
        } label: {
            HStack(spacing: 5) {
                Text(mode.label)
                    .font(.caption.weight(.semibold))
                Text("\(count)")
                    .font(.caption2.monospacedDigit())
                    .opacity(0.8)
            }
            .foregroundStyle(active ? Color.black : tint)
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(
                active ? tint : tint.opacity(0.14),
                in: Capsule()
            )
        }
        .buttonStyle(.plain)
    }

    private var liveScanningBanner: some View {
        HStack(spacing: 12) {
            ProgressView()
                .controlSize(.small)

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text("Scanning photos for jersey numbers… \(viewModel.analyzeCompleted)/\(max(1, viewModel.analyzeTotal))")
                        .font(.subheadline.weight(.semibold).monospacedDigit())
                        .foregroundStyle(.white)

                    Text("(\(viewModel.matchedPhotoCount) matched so far)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.teal)

                    if !viewModel.currentFileName.isEmpty {
                        Text("· \(viewModel.currentFileName)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }

                ProgressView(
                    value: Double(viewModel.analyzeCompleted),
                    total: Double(max(1, viewModel.analyzeTotal))
                )
                .tint(.teal)
            }

            Button("Cancel") {
                viewModel.cancelAnalysis()
            }
            .controlSize(.small)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(Color.teal.opacity(0.16))
    }

    private var previewCanvas: some View {
        GeometryReader { geo in
            ZStack {
                Color(nsColor: NSColor(calibratedWhite: 0.11, alpha: 1.0))

                if let image = viewModel.previewImage {
                    Image(nsImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .overlay {
                            if viewModel.showBoundingBoxes, let result = viewModel.selectedResult {
                                GeometryReader { imgGeo in
                                    ZStack(alignment: .topLeading) {
                                        ForEach(result.detections) { det in
                                            if let personBox = det.personBox {
                                                let rect = CGRect(
                                                    x: personBox.x * imgGeo.size.width,
                                                    y: personBox.y * imgGeo.size.height,
                                                    width: personBox.width * imgGeo.size.width,
                                                    height: personBox.height * imgGeo.size.height
                                                )
                                                let boxColor: Color = det.isPrimarySubject ? .green : .cyan

                                                RoundedRectangle(cornerRadius: 4)
                                                    .stroke(boxColor, lineWidth: det.isPrimarySubject ? 2.5 : 1.8)
                                                    .frame(width: rect.width, height: rect.height)
                                                    .position(x: rect.midX, y: rect.midY)

                                                Text("#\(det.number) · \(Int(round(det.confidence * 100)))%\(det.source == .burstPropagated ? " ↻" : "")\(det.isPrimarySubject ? " ★" : "")")
                                                    .font(.caption2.weight(.bold).monospacedDigit())
                                                    .foregroundStyle(.black)
                                                    .padding(.horizontal, 6)
                                                    .padding(.vertical, 2)
                                                    .background(boxColor, in: Capsule())
                                                    .position(
                                                        x: min(max(rect.midX, 42), max(42, imgGeo.size.width - 42)),
                                                        y: max(14, rect.minY - 12)
                                                    )
                                            }

                                            if viewModel.showTorsoBoxes, let torsoBox = det.torsoBox {
                                                let tRect = CGRect(
                                                    x: torsoBox.x * imgGeo.size.width,
                                                    y: torsoBox.y * imgGeo.size.height,
                                                    width: torsoBox.width * imgGeo.size.width,
                                                    height: torsoBox.height * imgGeo.size.height
                                                )
                                                Rectangle()
                                                    .stroke(Color.yellow.opacity(0.85), style: StrokeStyle(lineWidth: 1.3, dash: [5, 4]))
                                                    .frame(width: tRect.width, height: tRect.height)
                                                    .position(x: tRect.midX, y: tRect.midY)
                                            }
                                        }
                                    }
                                }
                            }
                        }
                        .frame(
                            maxWidth: max(120, geo.size.width - 40),
                            maxHeight: max(120, geo.size.height - 40)
                        )
                        .shadow(color: .black.opacity(0.5), radius: 14, x: 0, y: 6)
                } else {
                    Text(viewModel.filteredURLs.isEmpty ? "No photos match this filter." : "Loading preview…")
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            .onTapGesture {
                viewModel.resignTextFieldFocus()
            }
        }
    }

    private var manualTagStrip: some View {
        HStack(spacing: 10) {
            if let url = viewModel.selectedPhotoURL {
                Text(url.lastPathComponent)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)

                Divider()
                    .frame(height: 16)

                let detections = viewModel.selectedResult?.detections ?? []
                let filteredOut = viewModel.filteredOutDetections(for: url)
                if detections.isEmpty && filteredOut.isEmpty {
                    Text("No number detected (will stay untouched)")
                        .font(.caption)
                        .foregroundStyle(.orange)
                } else {
                    HStack(spacing: 6) {
                        ForEach(detections) { det in
                            HStack(spacing: 4) {
                                if let jc = det.jerseyColor {
                                    Menu {
                                        Button {
                                            viewModel.addTeamColor(jc)
                                        } label: {
                                            Label("Add to Team Colors (\(jc.hexString))", systemImage: "plus.circle.fill")
                                        }

                                        Button {
                                            viewModel.setOnlyTeamColor(jc)
                                        } label: {
                                            Label("Filter to Only This Color (\(jc.hexString))", systemImage: "tshirt.fill")
                                        }

                                        Divider()

                                        Button(role: .destructive) {
                                            viewModel.removeJerseyNumber(det.number, from: url)
                                        } label: {
                                            Label("Remove #\(det.number) from Photo", systemImage: "xmark.circle")
                                        }
                                    } label: {
                                        HStack(spacing: 5) {
                                            Circle()
                                                .fill(Color(
                                                    red: Double(jc.red) / 255.0,
                                                    green: Double(jc.green) / 255.0,
                                                    blue: Double(jc.blue) / 255.0
                                                ))
                                                .frame(width: 10, height: 10)
                                                .overlay(Circle().strokeBorder(Color.white.opacity(0.85), lineWidth: 1))
                                            Text("\(viewModel.currentConfig.sanitizedFolderPrefix)\(det.number)\(det.source == .burstPropagated ? " ↻" : "")")
                                                .font(.caption.weight(.semibold).monospaced())
                                        }
                                    }
                                    .menuStyle(.borderlessButton)
                                    .fixedSize()
                                    .help(det.source == .burstPropagated
                                          ? "Synced from adjacent burst frame · click to sample #\(det.number)'s jersey color"
                                          : "Click to sample #\(det.number)'s jersey color as your Team or Libero color")
                                } else {
                                    Text("\(viewModel.currentConfig.sanitizedFolderPrefix)\(det.number)\(det.source == .burstPropagated ? " ↻" : "")")
                                        .font(.caption.weight(.semibold).monospaced())
                                }

                                Button {
                                    viewModel.removeJerseyNumber(det.number, from: url)
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .font(.caption2)
                                }
                                .buttonStyle(.plain)
                                .help("Remove #\(det.number) from this photo")
                            }
                            .foregroundStyle(.white)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Color.teal.opacity(0.45), in: Capsule())
                        }

                        // Dimmed chips for detections filtered out by Team Color / Roster (1-click to include their jersey color!)
                        ForEach(filteredOut.prefix(3)) { det in
                            if let jc = det.jerseyColor {
                                Menu {
                                    Button {
                                        viewModel.addTeamColor(jc)
                                    } label: {
                                        Label("Add to Team Colors (\(jc.hexString))", systemImage: "plus.circle.fill")
                                    }

                                    Button {
                                        viewModel.setOnlyTeamColor(jc)
                                    } label: {
                                        Label("Filter to Only This Color (\(jc.hexString))", systemImage: "tshirt.fill")
                                    }
                                } label: {
                                    HStack(spacing: 5) {
                                        Circle()
                                            .fill(Color(
                                                red: Double(jc.red) / 255.0,
                                                green: Double(jc.green) / 255.0,
                                                blue: Double(jc.blue) / 255.0
                                            ))
                                            .frame(width: 9, height: 9)
                                            .overlay(Circle().strokeBorder(Color.white.opacity(0.6), lineWidth: 1))
                                        Text("#\(det.number) (filtered)")
                                            .font(.caption2.monospaced())
                                    }
                                }
                                .menuStyle(.borderlessButton)
                                .fixedSize()
                                .foregroundStyle(.white.opacity(0.75))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(Color.purple.opacity(0.28), in: Capsule())
                                .help("Filtered out by Team Color/Roster — click to include \(jc.hexString) as Team or Libero/2nd jersey color")
                            }
                        }
                    }
                }

                Spacer()

                HStack(spacing: 6) {
                    TextField("Add #", text: $viewModel.manualJerseyInput)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 72)
                        .font(.caption.monospaced())
                        .onSubmit {
                            viewModel.addManualJerseyNumber()
                        }

                    Button("Tag") {
                        viewModel.addManualJerseyNumber()
                    }
                    .controlSize(.small)
                    .disabled(viewModel.manualJerseyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(Color(nsColor: NSColor(calibratedWhite: 0.14, alpha: 1.0)))
    }

    private var filmstripBar: some View {
        VStack(spacing: 0) {
            HStack {
                Text("\(viewModel.filteredURLs.count) shown · ←/→ browse · click tag or type Add # to correct tricky net shots")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Spacer()
            }
            .padding(.horizontal, 14)
            .padding(.top, 5)

            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: true) {
                    LazyHStack(spacing: 10) {
                        ForEach(viewModel.filteredURLs, id: \.self) { url in
                            let isSelected = (viewModel.selectedPhotoURL == url)
                            let res = viewModel.effectiveResult(for: url)
                            let nums = res?.uniqueNumbers ?? []

                            VStack(spacing: 3) {
                                ZStack(alignment: .bottomLeading) {
                                    Button {
                                        viewModel.resignTextFieldFocus()
                                        viewModel.selectPhoto(url)
                                    } label: {
                                        ZStack {
                                            RoundedRectangle(cornerRadius: 6)
                                                .fill(Color.white.opacity(0.06))
                                                .frame(width: 74, height: 74)

                                            if let thumb = viewModel.thumbnails[url] {
                                                Image(nsImage: thumb)
                                                    .resizable()
                                                    .aspectRatio(contentMode: .fill)
                                                    .frame(width: 70, height: 70)
                                                    .clipShape(RoundedRectangle(cornerRadius: 4))
                                            } else {
                                                Image(systemName: "photo")
                                                    .foregroundStyle(.secondary)
                                            }
                                        }
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 6)
                                                .strokeBorder(
                                                    isSelected ? Color.accentColor : Color.white.opacity(0.14),
                                                    lineWidth: isSelected ? 2.5 : 1
                                                )
                                        )
                                    }
                                    .buttonStyle(.plain)

                                    if !nums.isEmpty {
                                        Text(nums.prefix(2).map { "#\($0)" }.joined(separator: " "))
                                            .font(.system(size: 10, weight: .bold).monospacedDigit())
                                            .foregroundStyle(.black)
                                            .padding(.horizontal, 5)
                                            .padding(.vertical, 1)
                                            .background(Color.green, in: Capsule())
                                            .padding(4)
                                    } else if viewModel.hasRawDetections(for: url) {
                                        Image(systemName: "line.3.horizontal.decrease")
                                            .font(.system(size: 9, weight: .bold))
                                            .foregroundStyle(.white)
                                            .padding(.horizontal, 5)
                                            .padding(.vertical, 2)
                                            .background(Color.purple.opacity(0.85), in: Capsule())
                                            .padding(4)
                                    } else if res != nil {
                                        Text("—")
                                            .font(.system(size: 10, weight: .bold))
                                            .foregroundStyle(.white)
                                            .padding(.horizontal, 5)
                                            .padding(.vertical, 1)
                                            .background(Color.orange.opacity(0.75), in: Capsule())
                                            .padding(4)
                                    }
                                }
                                .contextMenu {
                                    Button {
                                        viewModel.revealPhotoInFinder(url)
                                    } label: {
                                        Label("Reveal in Finder", systemImage: "folder")
                                    }
                                }

                                Text(url.lastPathComponent)
                                    .font(.caption2)
                                    .foregroundStyle(isSelected ? .white : .secondary)
                                    .lineLimit(1)
                                    .frame(width: 74)
                            }
                            .id(url)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                }
                .onChange(of: viewModel.selectedPhotoURL) { _, newURL in
                    if let newURL {
                        withAnimation(.easeInOut(duration: 0.15)) {
                            proxy.scrollTo(newURL, anchor: .center)
                        }
                    }
                }
            }
        }
        .frame(height: 128)
        .background(Color(nsColor: NSColor(calibratedWhite: 0.14, alpha: 1.0)))
    }

    // MARK: - Helper Text

    private var conflictPolicyHelpText: String {
        switch viewModel.conflictPolicy {
        case .skipExisting:
            return "Safe default: never overwrites hand-edited files already in jersey folders."
        case .rename:
            return "Keeps existing files untouched and saves numbered copies (_2, _3). Re-running on the same folder creates new copies of every matched photo."
        case .overwrite:
            return "Warning: replaces existing files with the same name inside jersey folders."
        }
    }

    private func sortSummaryBreakdownText(_ summary: SortBatchSummary) -> String {
        var parts: [String] = [
            "\(summary.createdFolders.count) folder\(summary.createdFolders.count == 1 ? "" : "s")"
        ]
        if summary.filteredOutSkippedCount > 0 {
            parts.append("\(summary.filteredOutSkippedCount) filtered")
        }
        parts.append("\(summary.undetectedSkippedCount) undetected")
        if summary.skippedExistingFileCount > 0 {
            parts.append("\(summary.skippedExistingFileCount) existing skipped")
        }
        if summary.renamedFileCount > 0 {
            parts.append("\(summary.renamedFileCount) renamed")
        }
        return parts.joined(separator: " · ")
    }

    // MARK: - Drag and Drop Helper

    private func handleDrop(providers: [NSItemProvider]) -> Bool {
        guard let provider = providers.first(where: { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }) else {
            return false
        }
        provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
            let url: URL?
            if let data = item as? Data {
                url = URL(dataRepresentation: data, relativeTo: nil)
            } else if let nsURL = item as? URL {
                url = nsURL
            } else {
                url = nil
            }
            if let url {
                Task { @MainActor in
                    viewModel.handleDroppedURLs([url])
                }
            }
        }
        return true
    }
}
