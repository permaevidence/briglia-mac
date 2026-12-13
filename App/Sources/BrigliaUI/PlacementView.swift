import SwiftUI
import HostKit

extension UpdateDesk {
    func isReplacement() -> Bool {
        guard let paths = updates.paths, let t = UpdateTransactionFile.read(paths).value else { return false }
        return t.installed == updates.installed.path && t.replacement != nil
    }

    func place(_ request: PlacementRequest) async -> PlacementResult {
        guard let placement = updates.placement else { return .busy }
        return await placement(request)
    }
}

extension Questions {
    static func placementOpening(_ l: L) -> Question {
        Question(title: l("Briglia for Mac could not open.", "Non è stato possibile aprire Briglia per Mac."),
                 text: "", confirm: l("Open again", "Riapri"), cancel: l("Quit", "Esci"), action: .openAgain)
    }

    static func replacementFailed(_ l: L) -> Question {
        Question(title: l("The app could not be replaced.", "Non è stato possibile sostituire l’app."),
                 text: l("Download Briglia for Mac again from briglia.dev.", "Scarica di nuovo Briglia per Mac da briglia.dev."),
                 confirm: "", cancel: l("Quit", "Esci"), action: .none)
    }
}

/// No setup view (even behind a sheet) until placement and the first self check are decided.
public struct PlacementView: View {
    @ObservedObject var model: AppModel
    public init(model: AppModel) { self.model = model }

    static func message(_ result: PlacementResult, _ l: L) -> (text: String, button: String?) {
        let retry = l("Try again", "Riprova")
        switch result {
        case .move:
            return (l("Move Briglia to your Applications folder to continue.", "Sposta Briglia nella cartella Applicazioni per continuare."),
                    l("Move to Applications and reopen", "Sposta in Applicazioni e riapri"))
        case .waitingForLaunch:
            return (l("Finishing the move. macOS may ask you to confirm.",
                      "Spostamento in corso. macOS potrebbe chiederti di confermare."), nil)
        case .replace:
            return (l("The installed Briglia for Mac is damaged. You can replace it with this copy.",
                      "Briglia per Mac è danneggiato. Puoi sostituirlo con questa copia."),
                    l("Replace the damaged app", "Sostituisci l’app danneggiata"))
        case .open:
            let q = Questions.placementOpening(l)
            return (q.title, q.confirm)
        case .ineligible:
            return (l("Briglia could not confirm that this copy can replace the damaged app. Nothing was replaced.",
                      "Briglia non ha potuto verificare se questa copia può sostituire l’app danneggiata. Non è stato sostituito nulla."), retry)
        case .damaged:
            return (l("This copy of the app is damaged. Download it again from briglia.dev.",
                      "Questa copia dell’app è danneggiata. Scaricala di nuovo da briglia.dev."), nil)
        case .replacementFailed:
            let q = Questions.replacementFailed(l)
            return (q.title + " " + q.text, nil)
        case .moveFailed:
            return (l("Briglia could not move to Applications.", "Non è stato possibile spostare Briglia in Applicazioni."), retry)
        case .busy:
            return (l("Briglia could not check the installed app.", "Briglia non ha potuto controllare l’app installata."), retry)
        case .offline:
            return (l("Connect to the internet to set up Briglia.", "Connettiti a internet per configurare Briglia."), retry)
        case .unverified:
            return (l("Briglia could not verify this version. Setup has to wait.",
                      "Briglia non ha potuto verificare questa versione. Per configurarlo devi attendere."), retry)
        case .withdrawn:
            return (l("This version of Briglia for Mac was withdrawn. Download the current version from briglia.dev.",
                      "Questa versione di Briglia per Mac è stata ritirata. Scarica la versione attuale da briglia.dev."), nil)
        case .notPromoted:
            return (l("This version has not been released. You can’t set up Briglia yet.",
                      "Questa versione non è stata pubblicata. Non puoi ancora configurare Briglia."), retry)
        case .installed: return ("", nil)
        }
    }

    public var body: some View {
        VStack(spacing: 24) {
            Mascot(size: 76)
            if let result = model.placement {
                let message = Self.message(result, model.l)
                Text(message.text).font(Theme.title(21)).foregroundStyle(Theme.ink)
                    .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 12) {
                    Button(model.l("Quit", "Esci")) { model.quitPlacement() }.buttonStyle(Pill(filled: false))
                    if let button = message.button {
                        Button(button) { model.placementAction() }.buttonStyle(Pill())
                    }
                }
            } else {
                ProgressView()
            }
        }
        .padding(40).frame(width: 520, height: 360).background(Theme.paper)
    }
}
