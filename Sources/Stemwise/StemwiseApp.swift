import StemwiseCore
import SwiftUI

@main struct Stemwise: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    private var studio: Studio { delegate.studio }

    var body: some Scene {
        Window("Stemwise", id: "main") {
            Mixer(studio: studio)
                // A hidden title bar still contributes to the window's content size.
                .padding(.top, -NSWindow.frameRect(forContentRect: .zero, styleMask: .titled).height)
                .windowDismissBehavior(studio.busy ? .disabled : .automatic)
                .onOpenURL { studio.open($0) }
                .onDisappear { studio.close() }
                .preferredColorScheme(.dark)
        }
        .windowStyle(.hiddenTitleBar)
        .windowBackgroundDragBehavior(.enabled)
        .windowResizability(.contentSize)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Open Audio…") { studio.chooseFile() }.keyboardShortcut("o").disabled(studio.busy)
                Button("Export Stems…") { studio.export(.stems) }.keyboardShortcut("e")
                    .disabled(!studio.canExport(.stems))
            }
        }
    }
}

@MainActor final class AppDelegate: NSObject, NSApplicationDelegate {
    let studio = Studio()

    func applicationWillTerminate(_ notification: Notification) {
        studio.close()
        SessionIO.waitForInference()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if studio.recording { studio.record() }
        guard studio.busy else { return .terminateNow }
        // Let FFmpeg drain the pipe or finish the staged export before closing.
        Task {
            while studio.busy { try? await Task.sleep(for: .milliseconds(50)) }
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}
