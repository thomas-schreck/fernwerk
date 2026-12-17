// German translations: Core. Keys are the English source texts passed to L().
extension L10n {
    static let deCore: [String: String] = [
        // Configuration
        "The configuration is larger than %ld KiB.": "Die Konfiguration ist größer als %ld KiB.",
        "The configuration is not valid JSON.": "Die Konfiguration ist kein gültiges JSON.",
        "The configuration must be a JSON object.": "Die Konfiguration muss ein JSON-Objekt sein.",
        "Unknown key \"%@\".": "Unbekannter Schlüssel „%@“.",
        "\"mounts\" must be a list.": "„mounts“ muss eine Liste sein.",
        "At most %ld mounts are allowed.": "Höchstens %ld Mounts sind erlaubt.",
        "Mount %ld: the name \"%@\" is used twice.": "Mount %ld: Der Name „%@“ kommt doppelt vor.",
        "Mount %ld must be a JSON object.": "Mount %ld muss ein JSON-Objekt sein.",
        "Mount %ld: unknown key \"%@\".": "Mount %ld: unbekannter Schlüssel „%@“.",
        "Mount %ld: \"name\" must be 1 to 32 characters a-z, 0-9 or -, starting with a letter or digit.":
            "Mount %ld: „name“ muss 1 bis 32 Zeichen aus a-z, 0-9 oder - haben und mit Buchstabe oder Ziffer beginnen.",
        "Mount %ld: \"host\" must be a Host alias from ~/.ssh/config (letters, digits, . _ -).":
            "Mount %ld: „host“ muss ein Host-Alias aus ~/.ssh/config sein (Buchstaben, Ziffern, . _ -).",
        "Mount %ld: \"path\" must be an absolute path without . or .. components.":
            "Mount %ld: „path“ muss ein absoluter Pfad ohne . oder .. sein.",
        "Mount %ld: \"label\" must be 1 to 64 characters without control characters.":
            "Mount %ld: „label“ muss 1 bis 64 Zeichen ohne Steuerzeichen haben.",
        "Mount %ld: \"read_only\" must be true or false.": "Mount %ld: „read_only“ muss true oder false sein.",
    ]
}
