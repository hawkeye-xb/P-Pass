---
title: "Fotos auf dem Handy löschen und die Kopie auf dem Computer behalten"
description: "P-Pass sichert Fotos in eine Richtung in normale Ordner auf deinem Computer. Vor der Speicherfreigabe prüft es jede Originaldatei direkt auf der Festplatte und verschiebt nur in den 30-Tage-Papierkorb."
date: 2026-12-25
tags: [anleitung, speicher-freigeben, einweg-backup, handy-speicher]
lang: de
draft: false
---

P-Pass führt ein reines Einweg-Backup aus. Sobald ein Foto oder Video in einem normalen Ordner auf deinem Computer gespeichert ist, liegt es dort eigenständig. Ganz gleich, ob du Speicherplatz über P-Pass freigibst oder Fotos direkt in der Fotos-App deines Handys löschst, die Originaldatei auf dem Computer bleibt unberührt.

Bevor P-Pass eine Datei auf deinem Handy entfernt, prüft es live auf der Festplatte deines Computers, ob das passende Original vorhanden ist und die Dateigröße übereinstimmt. Geprüfte Kopien auf dem Handy landen anschließend im 30-Tage-Papierkorb des Systems und werden nie direkt endgültig gelöscht.

## Warum bleibt die Computer-Kopie nach dem Löschen erhalten?

Viele Cloud-Fotodienste arbeiten mit Zwei-Wege-Synchronisierung über alle Geräte hinweg: Löschst du eine Aufnahme auf dem Handy, verschwindet sie auch aus der Cloud. P-Pass verzichtet bewusst auf Zwei-Wege-Synchronisierung. Dateien im Computer-Ordner bleiben unabhängig davon erhalten, was du später auf dem Handy entfernst.

Umgekehrt gilt dasselbe: Löschst du eine Datei nur im Computer-Ordner, während sie auf dem Handy noch im gewählten Backup-Bereich liegt, sichert das Handy sie beim nächsten Lauf erneut. Möchtest du ein Foto an beiden Orten entfernen, lösche es zuerst auf dem Handy und anschließend im Ordner auf dem Computer.

## Wie verhindert „Handy-Speicher freigeben“ versehentlichen Verlust?

P-Pass verlässt sich vor dem Aufräumen nie allein auf einen gespeicherten Status auf dem Handy. Jede Bereinigung durchläuft zwei Prüfungen:

1. **Live-Festplattenprüfung auf dem Computer**: Bevor ein Eintrag auf dem Handy angetastet wird, fragt das Handy beim Computer an, ob die zugehörige Originaldatei tatsächlich auf dem Laufwerk liegt und die erwartete Dateigröße hat. Ist der Computer offline, eine externe Festplatte getrennt oder eine Datei auf dem Laufwerk nicht vorhanden, bleiben diese Fotos auf dem Handy. Aufnahmen, die nach dem Backup auf dem Handy bearbeitet wurden, überspringt P-Pass automatisch.
2. **Nur System-Papierkorb statt endgültigem Löschen**: Verifizierte Aufnahmen wandern auf dem iPhone in **Zuletzt gelöscht** und ab Android 11 in den System-**Papierkorb**, wo sie 30 Tage wiederherstellbar bleiben. Wenn du den Speicher sofort brauchst, leerst du den Papierkorb direkt in der Fotos- oder Galerie-App. Da Android 8 bis 10 keine System-Papierkorb-API bietet, ist die Ein-Tippen-Speicherfreigabe auf diesen älteren Versionen abgeschaltet, um unumkehrbares Löschen auszuschließen.

## Welche Fotos bleiben standardmäßig geschützt?

Du öffnest die Speicherfreigabe im Tab **Backup** oder direkt in einem Quellalbum unter **Meine Alben**. Die Voreinstellungen sind bewusst vorsichtig gewählt:

- **Älter als 30 Tage und Favoriten geschützt**: Standardmäßig wählt P-Pass Aufnahmen älter als 30 Tage aus und lässt den Favoritenschutz aktiv. Du kannst den Zeitraum auf 7 Tage, 90 Tage oder alle gesicherten Fotos umstellen und einzelne Einträge in der Vorschauliste abwählen.
- **Beide Teile eines Live Photos müssen geprüft sein**: P-Pass überprüft sowohl das Standbild als auch den zugehörigen Videoclip auf dem Computer. Fehlt der Videoclip, wird das Live Photo übersprungen.
- **Freigegebene Drittanbieter-Ordner bleiben unangetastet**: Eigenständige lokale Ordner, die per Ordnerfreigabe hinzugefügt wurden (etwa von Kamera-Apps), schließt P-Pass von der Speicherfreigabe aus.
- **Einzeln oder in kleiner Auswahl entfernen**: Wenn du nur wenige Aufnahmen löschen möchtest, markiere sie unter **Fotos** oder **Alben** und tippe auf die Option zum Entfernen vom Handy, oder entferne eine geöffnete Aufnahme direkt in der Vollbildansicht. Auch Einzel- und Stapelentfernungen führen dieselbe Live-Festplattenprüfung aus und verschieben Dateien in den 30-Tage-Papierkorb.

## Worauf solltest du vor dem Aufräumen achten?

- **Falls iCloud-Fotos auf deinem iPhone aktiv ist**: Das Verschieben in **Zuletzt gelöscht** entfernt diese Aufnahmen zugleich aus iCloud-Fotos, während die Datei im Computer-Ordner erhalten bleibt. Sind solche Fotos betroffen, zeigt P-Pass vor deiner Bestätigung eine ausdrückliche Warnung an.
- **Der Computer-Ordner wird zur einzigen Kopie**: Sobald die Handy-Kopien gelöscht sind, liegt die einzige verbliebene Datei auf deinem Computer oder deiner externen Festplatte. Kopiere diesen Ordner regelmäßig auf eine zweite Festplatte oder einen weiteren Computer.
- **Nach Ablauf der iOS-Testphase**: Auf dem iPhone pausieren neue Backups sowie die Speicherfreigabe und das Entfernen vom Handy. Du kannst einmalig eine kostenlose 7-tägige Verlängerung manuell aktivieren; danach ist für die Fortsetzung die einmalige Freischaltung erforderlich. Bereits auf dem Computer gesicherte Fotos kannst du jederzeit kostenlos ansehen, als Live Photos abspielen und zurück auf dein iPhone speichern.

Allgemeine Fragen und Downloads für alle Plattformen findest du auf der [P-Pass-Startseite](/de/) und in den [FAQ (EN)](/faq/).
