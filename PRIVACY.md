# Datenschutzerklärung / Privacy Policy – MotoManager (iOS)

Stand / Last updated: 23. Dezember 2026

## Deutsch

**Kurzfassung:** MotoManager ist eine Client-App für einen Server, den du selbst betreibst. Der Entwickler der App erhebt, speichert oder verarbeitet keine Daten von dir.

### Wohin gehen deine Daten?

Alle Inhalte, die du in der App erfasst (Motorräder, Tankungen, Wartungen, Mängel, Teile, Dokumente, Fotos), werden lokal auf deinem Gerät gespeichert und mit genau dem MotoManager-Server synchronisiert, dessen Adresse du beim Anmelden einträgst. Diesen Server betreibst du selbst oder eine Person deines Vertrauens; der Entwickler der App hat keinen Zugriff darauf. Die App kommuniziert mit keinem anderen Dienst.

### Berechtigungen

Alle Berechtigungen sind optional; die App funktioniert ohne sie vollständig.

- **Standort (nur bei Nutzung):** um beim Erfassen einer Tankung die passende Tankstelle vorzuschlagen oder anzulegen. Die Koordinaten werden nur mit deinem Server geteilt.
- **Kamera:** um den Kilometerstand vom Kombiinstrument abzulesen und Etiketten von Teilen und Lagerorten zu scannen. Die Erkennung läuft auf dem Gerät.
- **Lokales Netzwerk:** um einen Brother-Etikettendrucker zu finden und Etiketten zu drucken.
- **Bluetooth:** um einen Batteriemonitor am Motorrad auszulesen. Die Funktion ist ausgeschaltet, bis du sie in den Einstellungen einschaltest; erst dann fragt die App nach Bluetooth. Ausgelesen wird auf Wunsch auch im Hintergrund während einer Aufzeichnung. Die Messwerte (etwa Spannung, Ladezustand, Temperatur und Motorzustand, mit Zeitpunkt und Name des Monitors) werden nur an deinen Server gesendet, damit dort ein Verlauf entsteht. Nach dem Verbinden sendet die App ausserdem die Firmware-Version und den Platinentyp des Monitors an deinen Server; wer ihn verwaltet, sieht dort, welche Version auf welchem Motorrad und bei welchem Benutzer läuft. Beides lässt sich in den Einstellungen des Batteriemonitors gemeinsam ausschalten. Aufzeichnungen bleiben auf dem Gerät, solange du sie nicht selbst teilst.
- **Mitteilungen:** für optionale, lokal geplante Erinnerungen an fällige Wartungen.

### Kein Tracking

Die App enthält keine Analyse-, Werbe- oder Tracking-Bibliotheken und sendet keine Nutzungs- oder Absturzdaten an den Entwickler. Absturzberichte und Statistiken, die Apple gemäss deinen iOS-Einstellungen mit Entwicklern teilt, unterliegen der Datenschutzerklärung von Apple.

### Anmeldedaten

Das Sitzungs-Token für deinen Server wird im iOS-Schlüsselbund gespeichert und beim Abmelden gelöscht. Passkeys werden von iOS verwaltet.

### Löschen

Deine Daten gehören dir: Lösche sie in der App oder auf deinem Server. Mit dem Löschen der App werden alle lokalen Daten entfernt.

### Kontakt

Fragen zur App: https://github.com/mightea/MotoManager-App/issues

## English

**In short:** MotoManager is a client app for a server you run yourself. The app's developer does not collect, store or process any of your data.

- Everything you enter in the app is stored on your device and synchronised only with the MotoManager server whose address you enter at login. You (or someone you trust) operate that server; the developer has no access to it. The app talks to no other service.
- Permissions are optional and the app works fully without them: location (while in use) to suggest or create the fuel station for a fill-up, shared only with your server; camera to read the odometer and scan part labels, processed on the device; local network to find and print on a Brother label printer; Bluetooth to read a battery monitor on the motorcycle (off until the user turns the feature on in the settings, which is also when the app asks for the permission), in the background only while the user records a ride (the readings, such as voltage, state of charge, temperature and engine state, with their time and the monitor's name, are sent only to your server to build a history there; after connecting, the app also sends the monitor's firmware version and board type to your server, whose administrator can see which version runs on which motorcycle and for which user; both can be switched off together in the battery monitor's settings; recordings stay on the device unless you share them yourself); notifications for optional, locally scheduled maintenance reminders.
- No analytics, advertising or tracking libraries; no usage or crash data is sent to the developer. Crash reports Apple shares according to your iOS settings are covered by Apple's privacy policy.
- The session token for your server is kept in the iOS keychain and removed on logout. Passkeys are managed by iOS.
- Delete your data in the app or on your server; deleting the app removes all local data.
- Contact: https://github.com/mightea/MotoManager-App/issues
