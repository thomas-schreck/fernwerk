import FernwerkCore
import Sparkle

/// Updates through Sparkle, as in hexwerk and lesewerk: reads the appcast of
/// the latest release (SUFeedURL in Info.plist), asks, then downloads,
/// verifies (EdDSA, SUPublicEDKey) and installs. Only the app is updated
/// by Sparkle; fernwerkd and the extension come with it in the bundle.
@MainActor
enum Updates {
    /// Only release builds update: `make dist UPDATES=1` sets
    /// FernwerkUpdates. Any other build (build number 1) would otherwise be
    /// replaced by the first release; the version alone does not tell, since
    /// it comes from Info.plist when there is no git tag.
    static let controller: SPUStandardUpdaterController? = {
        guard Bundle.main.infoDictionary?["FernwerkUpdates"] as? Bool == true else { return nil }
        return SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: nil, userDriverDelegate: nil)
    }()
}
