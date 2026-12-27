import SwiftUI
import AppKit
import BrigliaUI
import HostKit

final class AppDelegate: NSObject, NSApplicationDelegate {
    // Closing the window leaves the menu-bar icon and the assistant.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}

struct BrigliaApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    /// Not observed here: a new status comes every second, and each time macOS
    /// would draw the menu bar icon again. The views below follow the model.
    @State private var model = AppModel()
    @Environment(\.openWindow) private var openWindow

    var body: some Scene {
        Window(Flavor.appName, id: "main") {
            Root().environmentObject(model)
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentSize)
        // Keep the action alive even while there is no visible Root.
        .onChange(of: ObjectIdentifier(model), initial: true) { _, _ in
            model.connectUpdateWindow(open: { [openWindow] in openWindow(id: $0) },
                                      activate: { NSApp.activate(ignoringOtherApps: true) })
        }

        Window(Flavor.appName + " Settings", id: "settings") {
            Placed { SettingsHost() }.environmentObject(model)
        }
        .windowResizability(.contentSize)

        // Pairing an iPhone or Telegram (Beta B design §6). Closing it withdraws whatever it began.
        Window(Flavor.appName + " Pairing", id: "pairing") {
            Placed { PairingHost() }.environmentObject(model)
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentSize)

        MenuBarExtra {
            MenuContent().environmentObject(model)
        } label: {
            Image(systemName: "power.circle")
        }
    }
}

/// While the app is still on its way to Applications, every window shows only that.
struct Placed<Content: View>: View {
    @EnvironmentObject var model: AppModel
    @ViewBuilder let content: () -> Content

    var body: some View {
        if model.placing {
            PlacementView(model: model).onAppear { model.startWatching() }
        } else {
            content()
        }
    }
}

struct Root: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.openWindow) private var openWindow
    @Environment(\.appearsActive) private var appearsActive

    var body: some View {
        Group {
            // A leave under way or finished (or one whose record cannot be read) is shown, whatever setup says.
            if model.placing {
                PlacementView(model: model)
            } else if model.needsSetup && !model.showsLeave {
                SetupView(screen: model.setup, step: model.setupStep, steps: model.setupSteps, lang: model.lang, name: model.name,
                          providers: model.settings.providers) { model.setup($0) }
                    .disabled(model.question?.action == .openAgain)
                    // A rollback at launch can need another opening even before setup is finished.
                    .overlay {
                        if let question = model.question, question.action == .openAgain {
                            Theme.dim
                            QuestionSheet(question, answer: model.answer)
                        }
                    }
                    // The app keeps the Mac awake for setup only while this window is in front of the user.
                    .onAppear { model.setupWindow(visible: true) }
                    .onDisappear { model.setupWindow(visible: false) }
            } else {
                Group {
                    if model.showsLeave {
                        MainWindowView(face: model.face, lang: model.lang, question: model.question, model: model,
                                       assistants: model.assistantGridInput, perform: model.perform, answer: model.answer,
                                       openSettings: { openWindow(id: "settings") })
                    } else {
                        LiveChatWindow(model: model)
                    }
                }
                    .onAppear { model.mainWindow(visible: true) }
                    .onDisappear { model.mainWindow(visible: false) }
                    .onChange(of: appearsActive) { _, active in
                        if active { model.becameActive() }
                    }
            }
        }
        #if LAB || DRIVER
        .onReceive(NotificationCenter.default.publisher(for: LabScript.openSettings)) { _ in openWindow(id: "settings") }
        #endif
        .onChange(of: model.pairingWanted) { _, wanted in
            guard wanted else { return }
            model.pairingWanted = false
            openWindow(id: "pairing")
            NSApp.activate(ignoringOtherApps: true)
        }
        .onChange(of: model.settingsWanted) { _, wanted in
            guard wanted else { return }
            model.settingsWanted = false
            openWindow(id: "settings")
            NSApp.activate(ignoringOtherApps: true)
        }
        .onAppear {
            model.startWatching()
            #if LAB || DRIVER
            if Root.script == nil, let script = LabScript(model: model) {
                Root.script = script
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) { script.run() }
            }
            #endif
        }
    }
    #if LAB || DRIVER
    @MainActor static var script: LabScript?
    #endif
}

struct SettingsHost: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        SettingsView(state: model.settingsForWindow, lang: model.lang) { event in
            // "Stop using the app" is asked, and then followed, over the main window.
            if event == .stopUsingApp {
                openWindow(id: "main")
                NSApp.activate(ignoringOtherApps: true)
            }
            model.settings(event)
        }
            // [Update] can have been pressed here with the main window closed.
            .onChange(of: model.question?.action) { _, action in
                if action == .openAgain { openWindow(id: "main") }
            }
            // An unsubmitted key does not outlive the window.
            .onDisappear { model.settings(.closed) }
    }
}

struct PairingHost: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismissWindow) private var dismissWindow
    var body: some View {
        PairingView(screen: model.pairingScreen ?? .choose, lang: model.lang, name: model.name, token: $model.telegramToken,
                    send: { model.pairing($0) }, close: { dismissWindow(id: "pairing") },
                    channels: model.channelsPage, channel: { model.channel($0) })
            .onAppear { model.pairingOpened() }
            .onDisappear { model.pairingClosed() }
            // The flow ended at the user's choice (and only then): the window closes.
            .onChange(of: model.pairingDismissWanted) { _, wanted in
                guard wanted else { return }
                model.pairingDismissWanted = false
                dismissWindow(id: "pairing")
            }
    }
}

struct MenuContent: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        let face = model.face
        let l = model.l
        if !model.placing { Text(WindowModel.menuState(face)) }
        Divider()
        if !model.placing, !model.needsSetup, face.press != .none {
            Button(face.buttonLabel) { model.perform(face.press) }
        }
        Button(l("Open Briglia", "Apri Briglia")) {
            openWindow(id: "main")
            NSApp.activate(ignoringOtherApps: true)
        }
        if !model.placing, !model.needsSetup, !model.showsLeave {
            let start = model.newAssistantPress
            Button(l("New assistant", "Nuovo assistente")) {
                start?({
                    openWindow(id: "main")
                    NSApp.activate(ignoringOtherApps: true)
                })
            }
            .disabled(start == nil)
            if let hint = model.newAssistantHint { Text(hint) }
        }
        Divider()
        if model.placing {
            Button(l("Quit", "Esci")) { model.quitPlacement() }
        } else {
            Button(WindowModel.quitLabel(face, l)) { NSApp.terminate(nil) }
        }
    }
}
