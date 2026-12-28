import SwiftUI

struct PlaybackLifecycle: ViewModifier {
    @Environment(\.scenePhase) private var scenePhase

    func body(content: Content) -> some View {
        content
            .task {
                await SyncService.shared.start()
                // GitHub-imported custom sources update themselves; the
                // store throttles to twice a day and stays silent on failure.
                await CustomSourceStore.shared.checkForGitHubUpdates()
            }
            #if os(macOS)
            .onChange(of: scenePhase) { _, phase in
                if phase == .active {
                    PlayerService.shared.refreshPlaybackPresentation()
                    Task { await CustomSourceStore.shared.checkForGitHubUpdates() }
                }
                PlayerService.shared.checkpointPlayback()
                Task { await SyncService.shared.setForeground(phase == .active) }
            }
            #else
            .onChange(of: scenePhase) { phase in
                if phase == .active {
                    PlayerService.shared.refreshPlaybackPresentation()
                    Task { await CustomSourceStore.shared.checkForGitHubUpdates() }
                }
                PlayerService.shared.checkpointPlayback()
                Task { await SyncService.shared.setForeground(phase == .active) }
            }
            #endif
    }
}
