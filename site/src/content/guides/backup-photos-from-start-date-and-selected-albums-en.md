---
title: "Back up only new photos from a start date or selected albums"
description: "When your phone already holds tens of thousands of older photos, start incrementally with P-Pass: filter from your setup date onward, pick specific albums, add a local folder without full photo access, or send a few hand-picked items first."
date: 2026-12-25
tags: [guide, backup-range, start-date, privacy]
lang: en
draft: false
---

When a phone already holds tens of thousands of older photos, uploading the whole library on day one is rarely what you want. In **Backup range**, P-Pass lets you start with photos taken from your setup date onward, check only selected albums, add a standalone local folder without granting full Photos access, or send a few hand-picked files once. Originals still land in plain folders on your home Mac or Windows PC.

## Anchoring backup to your setup date

Under **Backup range**, **Backup time** offers a two-choice toggle: **From [date] onward** (anchored to the day you set it up) or **Include older photos**. There is no custom calendar picker for choosing an arbitrary past date.

That start date is stored locally as a fixed timestamp. Turning automatic backup off for a few days and back on later leaves the cutoff on that original day, so photos captured during the pause are not skipped.

To tell new shots from old ones, P-Pass reads EXIF or video container creation timestamps first and falls back to file modification time if capture metadata is missing. It ignores Android's media-store date-added field, preventing old photos copied back onto the phone or moved between folders from uploading as if they were shot today. When both capture time and modification time are missing, date-filtered runs skip the file.

## Narrowing scope by album, local folder, or manual pick

You can keep initial backup volume small in three ways:

- Check only the albums worth storing (such as your camera roll) and leave screenshots or chat-saved folders unchecked. The home screen waiting count tracks only selected sources, so unchecked albums are neither counted nor uploaded.
- Tap **Add a Folder** inside **Backup range** to back up a specific directory on your phone, such as a recording app folder under "On My iPhone" or local Android storage. If no system albums are checked, enabling automatic backup never asks for Photos library permission. Local on-device folders work (not external USB-C drives or cloud placeholder folders), and scans match photos and videos only. If folder access is later revoked in system settings, P-Pass pauses reconciliation and prompts you to re-authorize to avoid treating unreadable paths as deleted files.
- Use **Choose from Photos** or **Choose from Files** right after pairing to send a few test items once. Automatic backup stays off and photo permissions stay unchanged. On iOS, files picked through the system selector remain accessible while P-Pass is in the foreground; switching away pauses the send and returning resumes it.

Partial photo access and folder permission details are expanded in the [minimal-permission backup guide](/guides/backup-without-full-photo-access/).

## What happens when you change scope or run low on disk space?

Switching **Backup time** to **Include older photos**, or checking another album later, queues the newly included photos; files already on disk are deduplicated by content and never sent twice. Unchecking an album or removing a folder stops future uploads from that source while leaving already backed-up originals untouched. Each paired computer keeps its own backup range, so pairing a second machine never carries over the first machine's selections.

Skipping screenshots and bulk albums keeps disk usage down on the computer. If free space drops below about 5 GB, the phone warns early, and backup pauses cleanly if the drive fills up without deleting stored files. Later, **Change library location** in desktop Settings moves the entire library onto an external drive without re-pairing phones.

See supported devices and permission details on the [P-Pass homepage](/), in the [FAQ](/faq/), and across the [guides archive](/guides/).
