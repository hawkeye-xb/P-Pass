---
title: "Handy-Fotos auf eine externe Festplatte sichern: sicher auswerfen, Trennen und Umzug"
description: "P-Pass trennt den SQLite-Index und Vorschaubilder von deinen Originalfotos. So wirfst du externe Festplatten im Leerlauf sicher aus, setzt nach dem Abstecken fort und ziehst ohne Neukopplung um."
date: 2026-12-25
tags: [anleitung, externe-festplatte, speicher, desktop]
lang: de
draft: false
---

Sobald Handy-Fotos und Videos mehrere Hundert Gigabyte erreichen, wird der interne Speicher deines Computers schnell knapp. Viele Familien legen die Fotomediathek deshalb auf einer externen Festplatte ab oder ziehen sie später auf ein größeres Laufwerk um. P-Pass trennt Originaldateien vom lokalen Index, damit du die Platte im Leerlauf sicher auswerfen kannst, beim Abstecken nichts verloren geht und ein Plattenwechsel ohne erneutes Koppeln oder Hochladen funktioniert.

Externe Laufwerke machen bei Backup-Software meist an drei Stellen Ärger: Das Betriebssystem verweigert das Auswerfen wegen offener Dateien im Hintergrund, eine vergessene Festplatte verleitet das Programm zum Löschen des Index, oder nach einem Wechsel auf eine größere Platte müssen alle Handys erneut Zehntausende Bilder senden. Der Desktop-Dienst von P-Pass schließt diese drei Probleme über getrennte Speicherorte und eine Mediathek-Kennung auf dem Laufwerk aus.

## Sicher auswerfen ohne blockierte Dateien

Viele Backup-Programme blockieren das Auswerfen, weil sie Index-Datenbank, Übertragungsprotokolle und Vorschaubilder direkt im Foto-Ordner ablegen. P-Pass teilt beide Bereiche auf dem Computer klar auf:

- Auf der externen Festplatte bzw. im Mediathek-Ordner liegen nur deine unkomprimierten Originalfotos und Videos, der winzige Kennungsordner `.ppf/` und temporäre Dateien während eines aktiven Schreibvorgangs.
- Auf der internen Platte deines Computers speichert der Desktop-Dienst den SQLite-Index, die Vorschaubilder und den Übertragungsstatus nach Mediathek-ID getrennt (unter Application Support auf macOS und ProgramData beim Windows-Dienst).

Solange gerade kein Foto aktiv geschrieben wird, hält der Hintergrunddienst keine offenen Dateihandles im Foto-Ordner. Du kannst die Festplatte jederzeit über Finder, Explorer oder die Taskleiste sicher auswerfen. Selbst wenn du während des Schreibens einer einzelnen Datei auf Auswerfen klickst, stoppt der Dienst diese Datei, gibt alle Dateihandles frei und setzt das unvollständige Foto beim nächsten Anstecken am letzten Stand fort.

## Bleibt der Index erhalten, wenn die Platte fehlt?

Ja. Im Mediathek-Ordner speichert P-Pass die Kennungsdatei `.ppf/library-id`. Beim Start und vor jedem Schreibvorgang prüft der Desktop-Dienst, ob diese Kennung vorhanden ist und zur lokal gespeicherten Mediathek-ID passt.

Ist die externe Festplatte abgezogen oder hast du den Mediathek-Ordner verschoben oder umbenannt, stoppt P-Pass sofort jeden Zugriff und wechselt in den pausierten Zustand „Mediathek nicht gefunden“. Die Software deutet eine fehlende Platte nie als gelöschte Fotos, löscht den Index nicht und erstellt am alten Pfad auch keinen leeren Ersatzordner. Die Desktop-Ansicht zeigt den bisherigen Pfad zusammen mit einer Systembenachrichtigung.

Im Hintergrund prüft der Dienst alle 5 Sekunden, ob Laufwerk oder Ordner wieder da sind, und nimmt das Backup dann von selbst wieder auf. Wenn du nicht warten willst, klickst du im Fenster direkt auf „Erneut prüfen“. Die Fotos auf deinen Handys und bestehende Kopplungen bleiben unverändert.

## Komplettumzug auf eine größere Festplatte

Die Option „Mediathek-Speicherort ändern“ in den Desktop-Einstellungen führt einen vollständigen Umzug aus, statt lediglich einen Pfadtext zu überschreiben. Nachdem du einen neuen Ordner auf demselben oder einem anderen externen Laufwerk bestätigt hast, pausiert das Backup, zeigt den Fortschritt an und arbeitet drei Phasen ab:

1. Zuerst prüft P-Pass Ziel- und Quellordner. Eigene persönliche Dateien, die schon im Zielordner liegen, bleiben erhalten, solange ihre Namen nicht mit obersten Mediathek-Einträgen kollidieren; bei einem Namenskonflikt bricht der Vorgang vor dem Kopieren ab. Bei einem Laufwerkswechsel testet die App vorab die Leserechte aller Quelldateien.
2. Auf derselben Festplatte verschiebt P-Pass den Ordner direkt. Zwischen zwei Laufwerken nutzt P-Pass das jeweilige Systemwerkzeug (`ditto` auf macOS, `robocopy` auf Windows), um Originale, `.ppf/` und eigene Dateien im Ordner zu kopieren. Erst nachdem Dateigrößen, Änderungszeiten und jedes indexierte Foto überprüft sind, schaltet die App die Konfiguration um und entfernt den alten Ordner.
3. Änderst du während des Umzugs Inhalte im Quellordner, bricht der Vorgang sauber ab, löscht Teilkopien im Zielordner und lässt die ursprüngliche Mediathek unversehrt. Nach einem Stromausfall oder Beenden der App setzt der lokal gespeicherte Umzugsplan beim nächsten Start wieder auf.

Da `.ppf/library-id` mitwandert und der Index relative Pfade speichert, behält dein Computer seine Geräte-Identität. Deine Handys müssen keinen QR-Code neu scannen und senden bereits gesicherte Fotos kein zweites Mal.

## Welche Ordner P-Pass absichtlich ablehnt

Bei der Ersteinrichtung und beim Umzug blockiert P-Pass vier Ordnertypen vorab und nennt jeweils den Grund:

- Systemordner des Betriebssystems sowie persönliche Stammordner mit ständiger Bewegung wie Schreibtisch, Dokumente, Downloads oder der Bilder-Ordner selbst (standardmäßig legt P-Pass einen eigenen Unterordner `P-Pass Library` im Bilder-Ordner an).
- Synchronisierungsordner von Cloud-Diensten, weil deren Clients temporäre Dateien verschieben und die Indexierung stören können.
- Das bloße Stammverzeichnis einer externen Festplatte; lege auf dem Laufwerk stattdessen einen eigenen Unterordner an.
- Verbundene Netzlaufwerke, Netzwerkfreigaben oder Verknüpfungen auf entfernte Speicherorte.

## Was im Alltag wichtig bleibt

Auch auf einer externen Festplatte bleibt das Backup einseitig: Löschst du ein Foto auf dem Handy, bleibt die Kopie auf dem Laufwerk erhalten. Während einer Übertragung muss dein Computer wach bleiben. Ist die Festplatte getrennt oder dein Computer im Ruhezustand, warten neue Fotos einfach auf dem Handy, bis die Verbindung wieder steht.

Weitere Hinweise und Downloads für alle Plattformen findest du auf der [P-Pass-Startseite](/de/) und in den [FAQ (EN)](/faq/).
