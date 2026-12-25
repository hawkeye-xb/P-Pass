---
title: "Back up only new photos from a start date or selected albums"
description: "When your phone already holds tens of thousands of older photos, start incrementally with P-Pass: filter from your setup date onward, pick specific albums, add a local folder without full photo access, or send a few hand-picked items first."
date: 2026-12-25
tags: [guide, backup-range, start-date, privacy]
lang: en
draft: false
---

Old screenshots, chat downloads, and years of archived photos can add up to tens of thousands of files on a single phone. You do not need to dump all of them onto your home computer on day one. P-Pass lets you start small using selected albums, a standalone folder, a quick manual batch, or a cutoff locked to your setup date.

## Narrowing scope by album, local folder, or manual pick

Three options work alone or together without opening up your whole camera roll:

- Check only the albums worth keeping inside "Backup range" and leave screenshots or bulk chat folders unchecked. The waiting count on the home screen tracks only selected sources, so unchecked albums are neither counted nor uploaded.
- Tap "Add a Folder" inside "Backup range" to authorize a standalone directory on the device. If no system albums are checked, turning on automatic backup never prompts for Photos library access. Scans pick up photos and videos only, and platform directory limits differ: iOS covers local folders under "On My iPhone" (excluding external USB-C drives and cloud placeholder folders), while Android excludes system-protected paths such as `Android/data` and virtual cloud documents. If folder permission is revoked later in system settings, P-Pass pauses reconciliation and prompts you to re-authorize to avoid treating unreadable paths as deleted files.
- Use "Choose from Photos" or "Choose from Files" right after pairing to send a handful of test items once. Automatic backup stays off and photo permissions stay unchanged. On iOS 26 and newer, picked items keep transferring in the background after leaving P-Pass with progress on the Dynamic Island and lock screen; before iOS 26, leaving pauses the send and returning resumes it, though if iOS reclaims the process while away, temporary picker handles expire and the remaining items must be picked again. (Android holds persistent URI grants and does not hit that handle expiry.)

Partial photo access and folder permission details are expanded in the [minimal-permission backup guide](/guides/backup-without-full-photo-access/).

## Anchoring backup to your setup date

Under "Backup range", "Backup time" offers a two-choice toggle between "From [date] onward" (fixed to the day you set it up) and "Include older photos". There is no custom calendar picker for choosing an arbitrary past date.

That start date stays saved locally as a fixed timestamp. Turning automatic backup off for a few days and back on later keeps the cutoff on that original day, so photos captured during the pause are not skipped.

To tell new shots from old ones, P-Pass reads EXIF or video container creation timestamps first and falls back to file modification time if capture metadata is missing. It ignores Android's media-store date-added field, preventing old photos copied back onto the phone or moved between folders from uploading as if they were shot today. When both capture time and modification time are missing, date-filtered runs skip the file.

## What happens when you change scope or run low on disk space?

Switching "Backup time" to "Include older photos", or checking another album later, queues the newly included photos; files already on disk are deduplicated by content and never sent twice. Unchecking an album or removing a folder stops future uploads from that source while leaving already backed-up originals untouched. Each paired computer keeps its own backup range, so pairing a second machine never carries over the first machine's selections.

If free space on the home computer drops below about 5 GB, the phone warns early, and backup pauses cleanly if the drive fills up without deleting stored files. When an internal drive runs short, "Change library location" in desktop Settings moves the whole library onto an external drive without re-pairing phones.
