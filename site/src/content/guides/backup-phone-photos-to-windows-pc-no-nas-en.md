---
title: "Back up phone photos to a Windows PC without a NAS or Docker"
description: "Set up automatic full-resolution photo and video backup from iPhone and Android to plain folders on a 64-bit Windows PC with no NAS, Docker, or cloud account. Covers SmartScreen, QR pairing, external drives, and sleep limits."
date: 2026-12-25
tags: [guide, windows, desktop, photo-backup]
lang: en
draft: false
---

Buying a NAS or maintaining Docker containers is overkill when a 64-bit Windows PC already sits on a desk at home. P-Pass turns that PC into a backup target for both iPhones and Android phones with no cloud account in the middle. Originals stay readable right in File Explorer.

## Installing on Windows and pairing your phones

The Windows installer is not code-signed yet, so SmartScreen flags it with "Windows protected your PC" and an unknown publisher. After downloading from the official P-Pass page, click More info, verify the app name, and click Run anyway. Release artifacts include SHA-256 checksums and GitHub Release attestations if you want to verify the file before launching it, and the source is published under AGPL-3.0.

On Windows, P-Pass runs as a local background service. First launch asks you to pick a dedicated folder. System folders, your bare user profile directory, cloud-sync folders, bare external drive roots, and mapped network shares are all blocked. Standard user libraries (Desktop, Documents, Downloads, Pictures, Videos, and Music) are also blocked along with any custom subfolders created inside them. The only exception inside Pictures is P-Pass's built-in default `Pictures\P-Pass Library` (existing installs still using an older default folder name continue to work). Good choices are the default `Pictures\P-Pass Library`, a folder on another drive such as `D:\P-Pass Library`, or a standalone folder directly in your user profile directory outside those six standard folders.

Once the folder is ready, click "Show pairing QR" on Windows, scan it (or enter the pairing code) on the phone, type the 6-digit confirmation code back into the PC window, and click Allow. Phones connect directly over an encrypted link whenever reachable, falling back to an end-to-end encrypted relay that stores nothing and cannot read the files.

## External drives and library relocation

Original files write uncompressed to `originals/<device-id>/<year>/<month>/`. The SQLite index, thumbnails, and transfer logs sit separately on the system drive under `ProgramData`.

Because no open file handle lingers inside the photo folder when idle, an external USB drive ejects cleanly whenever transfers are quiet. Unplugging the drive pauses backup with a missing-library notice without wiping your index; plugging it back in resumes where it stopped. When you outgrow the drive, "Change library location" in desktop Settings runs Windows `robocopy` to copy originals and the `.ppf/` marker, checks sizes, timestamps, and indexed entries, and switches paths without re-pairing phones. For unplug recovery and relocation edge cases, read the [external drive backup guide](/guides/photo-backup-external-drive/).

## Offline PCs, phone deletions, and keeping a second copy

The Windows PC must be powered on and awake while phones upload new shots, load full originals, or stream videos. When the PC is asleep or off, new photos wait on the phone and resume automatically once reconnected, while cached thumbnails and album lists remain browsable offline.

Backup is strictly additive. Deleting a photo on your phone or running "Free up phone space" leaves the Windows original untouched. Removing a file only from the Windows folder while it remains within a phone's backup range causes the phone to upload it again next time. Because that PC drive is your single backup copy by default, copy the library folder to a second drive or computer periodically to guard against hardware failure.
