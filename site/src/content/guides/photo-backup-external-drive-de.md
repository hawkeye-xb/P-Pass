---
title: "Handy-Fotos auf eine externe Festplatte sichern: sicher auswerfen, Trennen und Umzug"
description: "P-Pass trennt den SQLite-Index und Vorschaubilder von deinen Originalfotos. So lassen sich externe Festplatten im Leerlauf sicher auswerfen, nach dem Abstecken fortsetzen und komplett umziehen."
date: 2026-12-25
tags: [anleitung, externe-festplatte, speicher, desktop]
lang: de
draft: false
---

Sobald Handy-Fotos und Videos mehrere Hundert Gigabyte erreichen, wird der interne Speicher des Computers schnell knapp. Viele Familien legen die Fotomediathek deshalb auf einer externen Festplatte ab oder ziehen eine bestehende Mediathek später auf ein größeres Laufwerk um. P-Pass trennt Originaldateien vom lokalen Index, damit sich externe Festplatten im Leerlauf sauber auswerfen lassen, beim Abstecken sicher pausieren und ohne erneutes Koppeln oder Hochladen umziehen können.

Bei externen Festplatten hakt es mit Backup-Programmen meist an drei Stellen: Das Betriebssystem verweigert das Auswerfen wegen offener Dateien im Hintergrund, eine vergessene Festplatte verleitet die Software zum Löschen ihres Index, oder der Wechsel auf eine größere Platte zwingt Handys zum erneuten Senden Zehntausender Dateien. Der Desktop-Dienst von P-Pass vermeidet alle drei Probleme durch getrennte Speicherorte und eine feste Mediathek-Kennung auf dem Laufwerk.

## Warum lässt sich eine externe Festplatte jederzeit sicher auswerfen?

Viele Programme blockieren das Auswerfen, weil Index-Datenbank, Übertragungsprotokolle und Vorschaubilder im selben Ordner wie die Fotos liegen. Solange der Hintergrunddienst läuft, bleiben Dateihandles offen. P-Pass teilt beide Bereiche auf dem Computer klar auf:

- **Auf der externen Festplatte bzw. im Mediathek-Ordner**: liegen nur deine unkomprimierten Originalfotos und Videos, ein winziger Kennungsordner `.ppf/` sowie temporäre Dateien, die während eines aktiven Schreibvorgangs auf demselben Laufwerk liegen müssen.
- **Im lokalen System-Anwendungsordner**: bleiben SQLite-Index, Vorschaubilder und Übertragungsstatus auf der internen Platte deines Computers (unter Application Support auf macOS oder ProgramData beim Windows-Dienst), getrennt nach Mediathek-ID.

Sobald gerade kein Foto aktiv geschrieben wird, hält der Hintergrunddienst null offene Handles im Foto-Ordner, sodass du das Laufwerk jederzeit im Finder, Explorer oder über die Taskleiste auswerfen kannst. Selbst wenn du mitten im Schreibvorgang eines einzelnen Fotos auf Auswerfen klickst, hält der Dienst diese Datei an, gibt seine Handles frei und setzt das unvollständige Foto beim nächsten Anstecken am letzten Stand fort.

## Löscht das Abstecken oder Umbenennen des Ordners den Index?

Nein. P-Pass speichert im Mediathek-Ordner die Kennungsdatei `.ppf/library-id`. Bei jedem Start und vor jedem Schreibvorgang prüft der Desktop-Dienst, ob diese Kennung existiert und mit der lokalen Mediathek-ID übereinstimmt.

Ist die externe Festplatte nicht angeschlossen oder hast du den Mediathek-Ordner verschoben oder umbenannt, stoppt der Dienst sofort jeden Lese- und Schreibzugriff und wechselt in den pausierten Zustand „Mediathek nicht gefunden“:

1. **Kein Raten, keine leeren Ersatzordner, kein Index-Verlust**: P-Pass wertet eine fehlende Festplatte nie als gelöschte Fotos und legt am alten Pfad auch keinen leeren Ordner neu an.
2. **Klare Statusmeldung**: Die Desktop-Startseite zeigt den pausierten Backup-Status samt dem bisherigen Pfad und sendet eine Systembenachrichtigung.
3. **Automatische Fortsetzung**: Im Hintergrund läuft alle 5 Sekunden eine Prüfung. Sobald du das Laufwerk wieder anschließt oder den Ordner zurücklegst, laufen Backups von selbst weiter, oder du klickst im Fenster direkt auf „Erneut prüfen“. Fotos auf den Handys und bestehende Kopplungen bleiben unverändert.

## Wie ziehst du die komplette Mediathek auf eine größere Festplatte um?

Die Option „Mediathek-Speicherort ändern“ in den Desktop-Einstellungen führt einen vollständigen Umzug aus, statt lediglich einen Pfadtext zu überschreiben. Nachdem du einen neuen Ordner auf demselben oder einem anderen externen Laufwerk gewählt und bestätigt hast, pausiert P-Pass das Backup und erledigt den Umzug in drei Schritten:

1. **Vorabprüfung auf Namenskonflikte und Leserechte**: Unabhängige persönliche Dateien, die bereits im Zielordner liegen, bleiben erhalten, sofern ihre Namen nicht mit obersten Mediathek-Einträgen kollidieren. Bei einem Namenskonflikt bricht P-Pass vor dem Kopieren ab; bei einem Laufwerkswechsel prüft es zuerst die Leserechte aller Quelldateien.
2. **Systemkopie und Einzeldatei-Prüfung**: Auf demselben Laufwerk wird der Ordner direkt verschoben. Zwischen verschiedenen Laufwerken nutzt P-Pass das Systemwerkzeug (`ditto` unter macOS, `robocopy` unter Windows), kopiert Originale, `.ppf/`-Kennung sowie eigene Dateien im Ordner und prüft Dateigrößen, Änderungszeiten und jedes indexierte Foto, bevor die Konfiguration umgestellt und der alte Ordner entfernt wird.
3. **Sicherer Abbruch bei Störungen**: Änderst du während des Umzugs Inhalte im Quellordner, bricht der Vorgang ab, räumt Teilkopien im Zielordner auf und lässt die ursprüngliche Mediathek unversehrt. Bei Stromausfall oder Beenden der App nimmt P-Pass den gespeicherten Umzugsplan beim nächsten Start wieder auf.

Da `.ppf/library-id` mitwandert und der Index relative Pfade speichert, behält dein Computer seine Geräte-Identität. Deine Handys müssen keinen QR-Code neu scannen und laden bereits gesicherte Fotos kein zweites Mal hoch.

## Welche Ordner blockiert P-Pass absichtlich?

Sowohl bei der Ersteinrichtung als auch bei „Mediathek-Speicherort ändern“ lehnt P-Pass vier Ordnertypen im Voraus ab und nennt den Grund:

- Systemordner des Betriebssystems sowie persönliche Stammordner mit ständiger Bewegung wie Schreibtisch, Dokumente, Downloads oder der Bilder-Ordner selbst (standardmäßig legt P-Pass einen eigenen Unterordner `P-Pass Library` im Bilder-Ordner an).
- Synchronisierungsordner von Cloud-Diensten, da deren Clients temporäre Dateien verschieben und die Indexierung stören.
- Das bloße Stammverzeichnis einer externen Festplatte (lege stattdessen einen eigenen Unterordner auf dem Laufwerk an).
- Verbundene Netzlaufwerke, Netzwerkfreigaben oder Verknüpfungen auf entfernte Speicherorte.

## Praktische Grenzen im Alltag

Wenn du ein Foto auf dem Handy löschst, bleibt die Kopie auf dem Computer oder der externen Festplatte erhalten. Während einer Übertragung muss der Computer wach bleiben; ist die Festplatte getrennt oder befindet sich der Computer im Ruhezustand, warten neue Fotos einfach auf dem Handy, bis die Verbindung wieder steht.

Weitere Hinweise und Downloads für alle Plattformen findest du auf der [P-Pass-Startseite](/de/) und in den [FAQ (EN)](/faq/).
