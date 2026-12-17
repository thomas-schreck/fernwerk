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
        // Daemon, doctor, CLI
        "%@ exists and is not Fernwerk's link.": "%@ existiert und ist nicht Fernwerks Verknüpfung.",
        "%@ via %@; options set by Fernwerk: %@": "%@ über %@; von Fernwerk gesetzte Optionen: %@",
        "%ld keys in the agent": "%ld Schlüssel im Agent",
        "Config": "Konfiguration",
        "Mount": "Mount",
        "Mount %@": "Mount %@",
        "No changes.": "Keine Änderungen.",
        "No mount named %@.": "Kein Mount namens %@.",
        "No mounts configured.": "Keine Mounts konfiguriert.",
        "SSH agent": "SSH-Agent",
        "SSH_AUTH_SOCK is not set; IdentityAgent in ~/.ssh/config can provide one.":
            "SSH_AUTH_SOCK ist nicht gesetzt; IdentityAgent in ~/.ssh/config kann einen Agent angeben.",
        "The File Provider is disabled: System Settings → General → Login Items & Extensions → File Providers.":
            "Der File Provider ist ausgeschaltet: Systemeinstellungen → Allgemein → Anmeldeobjekte & Erweiterungen → Dateianbieter.",
        "The agent holds no keys (or asks on use).": "Der Agent hat keine Schlüssel (oder fragt erst bei Benutzung).",
        "The agent socket does not exist.": "Der Agent-Socket existiert nicht.",
        "The config file cannot be read.": "Die Konfigurationsdatei kann nicht gelesen werden.",
        "The config file is not a regular file.": "Die Konfigurationsdatei ist keine normale Datei.",
        "The config file is missing.": "Die Konfigurationsdatei fehlt.",
        "The host alias is not defined in ~/.ssh/config.": "Der Host-Alias ist in ~/.ssh/config nicht definiert.",
        "The mount %@ is not in the Finder yet.": "Der Mount %@ ist noch nicht im Finder.",
        "activated: %@": "aktiviert: %@",
        "config error: %@": "Konfigurationsfehler: %@",
        "error: %@": "Fehler: %@",
        "fernwerkd did not answer in time.": "fernwerkd hat nicht rechtzeitig geantwortet.",
        "fernwerkd is not reachable: %@": "fernwerkd ist nicht erreichbar: %@",
        "linked %@": "verknüpft: %@",
        "pending: reload to activate": "wartet: zum Aktivieren neu laden",
        "pending: run `fernwerk reload` to activate": "wartet: zum Aktivieren `fernwerk reload` ausführen",
        "read-only": "schreibgeschützt",
        "refreshing: %@": "aktualisiere: %@",
        "Give a transfer id or --all.": "Transfer-ID oder --all angeben.",
        "no such transfer": "kein solcher Transfer",
        "id is not unique": "ID ist nicht eindeutig",
        "cancelled: %ld": "abgebrochen: %ld",
        "paused": "pausiert",
        "install-cli works only from inside Fernwerk.app.": "install-cli funktioniert nur aus Fernwerk.app heraus.",
        "%@ paused.": "%@ pausiert.",
        "%@ resumed.": "%@ fortgesetzt.",
        "Paused in Fernwerk": "In Fernwerk pausiert",
        "remote output: %@": "Ausgabe des Servers: %@",
        "removed: %@": "entfernt: %@",
        "root %@, %ld entries": "Wurzel %@, %ld Einträge",
        "ssh -G failed for this alias.": "ssh -G ist für diesen Alias fehlgeschlagen.",
        "ProxyJump and ProxyCommand are not supported.": "ProxyJump und ProxyCommand werden nicht unterstützt.",
        "ssh -G names no user and host for this alias.": "ssh -G nennt für diesen Alias keinen Nutzer und Host.",
        "The ssh target of this alias changed. Run fernwerk reload to accept it.":
            "Das ssh-Ziel dieses Alias hat sich geändert. Mit fernwerk reload übernehmen.",
        "The ssh target changed since activation.": "Das ssh-Ziel hat sich seit der Aktivierung geändert.",
    ]
}
