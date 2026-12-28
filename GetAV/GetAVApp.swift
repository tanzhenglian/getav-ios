import AVFAudio
import SwiftUI

@main
struct GetAVApp: App {
    @UIApplicationDelegateAdaptor(OrientationPolicy.self) private var orientationPolicy
    @StateObject private var homeCatalog: Catalog

    init() {
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback, policy: .longFormVideo)
        CatalogContentRules.shared.warmUp()
        let home = Catalog(page: .home)
        home.bootstrapHome()
        _homeCatalog = StateObject(wrappedValue: home)
    }

    var body: some Scene {
        WindowGroup {
            LibraryTabs(catalog: homeCatalog)
                .preferredColorScheme(.dark)
        }
    }
}
