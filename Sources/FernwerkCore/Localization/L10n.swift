import Foundation

/// Minimal localization as in the sibling projects (hexwerk issue #40).
///
/// String Catalogs need Xcode and the CLI has no resource bundle, so the
/// translations are compiled in: source texts are English literals passed to
/// `L(…)`, German translations live in the `de*` tables next to this file.
/// `LocalizationTests` checks that every literal has a translation with the
/// same format specifiers.
public enum L10n {
    public enum Language: String, Sendable, CaseIterable {
        case en, de
    }

    /// Forced language (tests). nil: follow the environment.
    nonisolated(unsafe) public static var override: Language?

    public static var language: Language { override ?? detected }

    static let detected = resolve(
        environment: ProcessInfo.processInfo.environment,
        preferred: Locale.preferredLanguages)

    /// `FERNWERK_LANG`, then the POSIX locale variables (set in terminals),
    /// then the macOS language list (GUI apps and launchd jobs get no LANG).
    static func resolve(environment env: [String: String], preferred: [String]) -> Language {
        for key in ["FERNWERK_LANG", "LC_ALL", "LC_MESSAGES", "LANG"] {
            if let v = env[key], !v.isEmpty { return language(of: v) }
        }
        return preferred.first.map(language(of:)) ?? .en
    }

    static func language(of identifier: String) -> Language {
        identifier.lowercased().hasPrefix("de") ? .de : .en
    }

    static let tables: [Language: [String: String]] = [.de: deCore.merging(deApp) { a, _ in a }]

    public static func translate(_ key: String) -> String {
        tables[language]?[key] ?? key
    }
}

/// Localized text for an English source literal. Always pass a literal so
/// the test can find it; use `%@`, `%ld`, `%lld` … for values.
public func L(_ key: String) -> String {
    L10n.translate(key)
}

public func L(_ key: String, _ args: any CVarArg...) -> String {
    // No locale on purpose: numbers must not get thousands separators.
    String(format: L10n.translate(key), arguments: args)
}
