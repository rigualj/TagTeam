import AppKit
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }
}

@main
struct TagTeamApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    private let viewModel = TagTeamViewModel()

    var body: some Scene {
        WindowGroup("TagTeam") {
            ContentView(viewModel: viewModel)
        }
        .windowStyle(.titleBar)
        .defaultSize(width: 1140, height: 760)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Open Sports Photo Folder…") {
                    viewModel.openFolderPicker()
                }
                .keyboardShortcut("o", modifiers: .command)

                Divider()

                Button("Analyze Folder") {
                    viewModel.startAnalysis()
                }
                .keyboardShortcut("r", modifiers: .command)
                .disabled(viewModel.imageURLs.isEmpty || viewModel.isAnalyzing || viewModel.isSorting)

                Button("Sort & Tag Matched Photos") {
                    viewModel.startSortAndTag()
                }
                .keyboardShortcut("e", modifiers: .command)
                .disabled(!viewModel.hasAnalyzedCurrentFolder || viewModel.matchedPhotoCount == 0 || viewModel.isSorting)

                Button("Reveal Output in Finder") {
                    viewModel.revealOutputInFinder()
                }
                .keyboardShortcut("r", modifiers: [.command, .shift])
                .disabled(viewModel.inputFolder == nil)

                Divider()

                Button("Open Latest Log") {
                    viewModel.openLatestLog()
                }
                .keyboardShortcut("l", modifiers: [.command, .shift])

                Button("Reveal Logs Folder in Finder") {
                    viewModel.revealLogsFolderInFinder()
                }
            }

            CommandMenu("Navigate") {
                Button("Previous Photo") {
                    viewModel.selectPreviousPhoto()
                }
                .keyboardShortcut("[", modifiers: .command)
                .disabled(viewModel.filteredURLs.isEmpty)

                Button("Next Photo") {
                    viewModel.selectNextPhoto()
                }
                .keyboardShortcut("]", modifiers: .command)
                .disabled(viewModel.filteredURLs.isEmpty)
            }
        }
    }
}
