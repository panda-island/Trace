import Foundation

struct AutomaticLimiterPreferences {
    var defaults: UserDefaults = .standard

    var isEnabled: Bool {
        get { defaults.object(forKey: "automaticLimiterEnabled") as? Bool ?? true }
        nonmutating set { defaults.set(newValue, forKey: "automaticLimiterEnabled") }
    }

    var hasAttemptedVPNSetup: Bool {
        get { defaults.bool(forKey: "automaticLimiterVPNSetupAttempted") }
        nonmutating set { defaults.set(newValue, forKey: "automaticLimiterVPNSetupAttempted") }
    }

    func shouldInstallVPN(userInitiated: Bool) -> Bool {
        isEnabled && (userInitiated || !hasAttemptedVPNSetup)
    }

    func shouldUpdateVPN(isEnabled: Bool, isOnDemandEnabled: Bool) -> Bool {
        isEnabled != self.isEnabled || isOnDemandEnabled != self.isEnabled
    }
}

struct LimiterSettings: Codable, Equatable, Sendable {
    static let defaults = LimiterSettings(download: 5, upload: 5)
    static let allowedMbps = 0.1 ... 1000.0

    let download: Double
    let upload: Double

    var isValid: Bool {
        Self.allowedMbps.contains(download) && Self.allowedMbps.contains(upload)
    }

    init(download: Double, upload: Double) {
        self.download = download
        self.upload = upload
    }

    init(configuration: [String: Any]?) {
        let configured = LimiterSettings(
            download: configuration?["downloadMbps"] as? Double ?? Self.defaults.download,
            upload: configuration?["uploadMbps"] as? Double ?? Self.defaults.upload
        )
        self = configured.isValid ? configured : Self.defaults
    }

    var configuration: [String: Any] {
        ["downloadMbps": download, "uploadMbps": upload]
    }
}

enum AccessNetwork: String, Codable, Sendable {
    case waiting, offline, wifi, lte, fiveG, otherCellular, unidentifiedCellular, other

    var usesCellular: Bool {
        switch self {
        case .lte, .fiveG, .otherCellular, .unidentifiedCellular: true
        default: false
        }
    }

    static func cellular(dataService: String?, technologies: [String: String], lte: String, fiveG: Set<String>) -> Self {
        let activeTechnology: String?
        if let dataService {
            activeTechnology = technologies[dataService]
        } else if technologies.count == 1 {
            activeTechnology = technologies.values.first
        } else {
            activeTechnology = nil
        }
        guard let activeTechnology else { return .unidentifiedCellular }
        if activeTechnology == lte { return .lte }
        if fiveG.contains(activeTechnology) { return .fiveG }
        return .otherCellular
    }
}

enum LimiterCommand: Codable, Sendable {
    case status
    case setRates(LimiterSettings)
}
