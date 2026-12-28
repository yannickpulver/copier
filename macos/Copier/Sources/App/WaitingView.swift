import CopierCore
import SwiftUI

/// Screen 1 — no card connected: one hint, and where Copier will look for duplicates.
struct WaitingView: View {
    @Bindable var model: BackupModel
    var router: AppRouter

    var body: some View {
        CardStage(title: "Insert a card") {
            Image(systemName: "sdcard")
                .font(.system(size: 48, weight: .light))
        } detail: {
            CheckLocationsButton(model: model, router: router)
        }
    }
}
