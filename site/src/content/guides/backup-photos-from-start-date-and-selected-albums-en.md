---
title: "Back up only new photos from a start date or selected albums"
description: "When your phone already holds tens of thousands of older photos, start incrementally with P-Pass: filter from your setup date onward, pick specific albums, add a local folder without full photo access, or send a few hand-picked items first."
date: 2026-12-25
tags: [guide, backup-range, start-date, privacy]
lang: en
draft: false
---

If your phone already holds tens of thousands of older photos, you do not have to upload the entire library on day one. After pairing an iPhone (iOS 16 or newer) or Android phone (Android 8.0 or newer) with an Apple silicon Mac or a 64-bit Windows PC, **Backup range** lets you back up only photos taken from your setup date onward, check selected albums, authorize a standalone local folder without granting full Photos access, or send a few hand-picked files once. Originals still land as plain files on the computer. Keep two rules in mind: **Backup time** toggles between your setup date onward and including older photos (rather than a custom past calendar picker), and changing scope later never deletes files already backed up to the computer.

## How does the start-date cutoff avoid re-uploading old moved photos?

Open **Backup range** on the phone, look under **Backup time**, and keep **From [date] onward** selected instead of **Include older photos**. That date anchors to the day you set up the scope and stays saved locally as a fixed timestamp. Even if you pause automatic backup for several days and turn it back on later, the cutoff stays anchored to that original day instead of sliding forward and skipping photos taken while paused.

When checking which items fall after the cutoff, P-Pass reads EXIF or video container creation timestamps first and falls back to file modification time only when capture metadata is missing. It ignores Android's media-store date-added field, so older photos copied back onto the phone or moved between folders are not misread as newly captured. If neither timestamp exists, date-filtered runs skip the file.

## How else can you narrow what backs up?

You can narrow the scope in three ways, alone or together:

- **Selected albums only**: Check only the albums worth keeping (for example, your camera roll) and leave screenshots or chat download folders unchecked. The waiting count on the home screen tracks only selected sources; unchecked albums are neither counted nor uploaded.
- **Standalone local folders without full Photos access**: In **Backup range**, tap **Add a Folder** to authorize a specific directory on your phone (such as a recording app folder under "On My iPhone" or local Android storage). If no system albums are checked, enabling automatic backup never requests access to your Photos library. Current boundaries apply: only local on-device folders work (not external USB-C drives or cloud placeholder folders), scans include only photos and videos, and if you later revoke folder access in system settings, P-Pass pauses reconciliation and asks you to re-authorize instead of assuming files were deleted.
- **Send a few hand-picked files first**: Right after pairing, use **Choose from Photos** or **Choose from Files** to send a quick test batch. Automatic backup remains off and photo permissions stay unchanged. On iOS, files selected through the system picker remain accessible only while P-Pass stays in the foreground; leaving pauses the send and returning resumes it.

See the [minimal-permission backup guide](/guides/backup-without-full-photo-access/) for more detail on folder grants and partial access.

## What happens when you change scope later or want to save computer disk space?

Adjusting **Backup range** later leaves existing computer backups intact:

- **Expanding scope**: Switching **Backup time** to **Include older photos** or checking an extra album queues the newly included shots. Files already on the computer are deduplicated by content and never uploaded a second time.
- **Narrowing scope**: Unchecking an album or removing a folder stops future uploads from that source immediately while keeping originals already saved on disk.
- **Separate rules per computer**: Backup range is stored per paired computer, so pairing the phone with a second machine never silently carries over the first machine's selections.

To keep disk usage light on the computer, leave screenshots and high-volume miscellaneous albums unchecked. When free space on the computer drops below roughly 5 GB, the phone warns early; if the disk fills completely, backup pauses without deleting stored files. When you eventually outgrow the internal drive, **Change library location** in desktop Settings moves the entire library to an external drive without re-pairing any phones.

More details and downloads: [P-Pass home](/), [FAQ](/faq/), [all guides](/guides/).
