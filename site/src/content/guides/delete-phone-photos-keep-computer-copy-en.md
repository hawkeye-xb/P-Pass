---
title: "Delete photos from your phone without losing the copy on your computer"
description: "P-Pass backs up photos one-way into plain folders on your computer, so deleting photos on your phone never deletes the computer copy. Before freeing phone space, it verifies every file on disk and moves phone copies to 30-day system trash."
date: 2026-12-23
tags: [guide, free-up-space, one-way-backup, phone-storage]
lang: en
draft: false
---

P-Pass runs one-way backups. Once a photo or video lands in a plain folder on your computer, it belongs to that folder on its own. Whether you clear space inside P-Pass or delete photos directly in your phone's Photos app, the original file on your computer stays untouched.

Before P-Pass removes anything from your phone, it checks your computer's disk to make sure each original file is present and matches in size. Verified phone copies then go to the system 30-day trash rather than being permanently erased.

## Why deleting on your phone keeps the computer copy

Most cloud photo libraries use two-way sync to mirror every device, so deleting a photo on your phone removes it from the cloud as well. P-Pass skips two-way sync on purpose. Files copied to your computer folder stay there independently, regardless of what you delete on the phone later.

The reverse is also true: if you delete a file only from the computer folder while it is still on your phone within your backup range, the phone will back it up again on the next run. To remove a photo from both places, delete it on your phone first, then remove the file from your computer folder.

## How "Free up phone space" avoids accidental loss

P-Pass does not rely on a local "backed up" flag on your phone alone. Every cleanup passes two checks:

1. **Live disk check on your computer first**: Before touching any item, your phone asks the computer to verify that the matching original file actually exists on disk with the expected file size. If your computer is offline, an external drive is unplugged, or a file is missing on disk, those items stay on your phone. Photos edited on the phone after backup are also skipped automatically.
2. **System trash only, never permanent deletion**: Verified items move to **Recently Deleted** on iPhone or system **Trash** on Android 11 and newer, where they stay recoverable for 30 days. Empty the system trash in your Photos or Gallery app whenever you want that storage back right away. Because Android 8 to 10 lacks a system trash API, one-tap space cleanup is disabled on those older versions to avoid irreversible deletion.

## What stays protected by default, and how to clean selectively

Open **Free up phone space** from the **Backup** tab (or from a source album in **My Albums**). Default settings are conservative:

- **Older than 30 days and favorites protected**: By default, P-Pass selects photos older than 30 days and keeps **Protect favorites** turned on. You can switch the cutoff to 7 days, 90 days, or all backed-up photos, and open the candidate list to uncheck individual items.
- **Both parts of a Live Photo must verify**: P-Pass checks that both the still image and its motion video clip are stored on your computer. Any Live Photo missing its motion clip is skipped.
- **Authorized third-party folders are not touched**: Standalone local folders added via folder permission (such as media folders saved by third-party camera apps) are excluded from space cleanup so P-Pass never alters another app's folder.
- **Single or batch removal**: If you only want to clear a few shots, select them in **Photos** or **Albums** and tap **Remove from phone**, or remove a single open item from the full-screen viewer (**Remove from phone only** on Android, **Remove** on iPhone). Single and batch removals run the same live disk check and move items to 30-day system trash.

## Three things to keep in mind before clearing your phone

- **If iCloud Photos is turned on on your iPhone**: Moving photos to **Recently Deleted** also removes them from iCloud Photos, while the copy in your computer folder remains safe. When affected photos are included, P-Pass shows an explicit warning before you confirm.
- **Your computer folder becomes the only copy**: Once phone copies are removed, the folder on your computer or external drive is the single remaining copy. Back that folder up to a second drive or another computer regularly in case a disk fails.
- **After the iOS trial ends**: On iPhone, new backups, **Free up phone space**, and **Remove from phone** pause; you can manually activate a one-time 7-day free grace period, and once that ends, resuming requires the lifetime unlock. Even without unlocking, photos already on your computer remain free to browse, play as Live Photos, and save back to your phone.

For general questions and download links across all platforms, see the [P-Pass homepage](https://p-pass.hawkeye-xb.com) and [FAQ](https://p-pass.hawkeye-xb.com/faq/).
