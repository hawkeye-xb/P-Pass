---
title: "Back up phone photos to a Windows PC without a NAS or Docker"
description: "Set up automatic full-resolution photo and video backup from iPhone and Android to plain folders on a 64-bit Windows PC with no NAS, Docker, or cloud account. Covers SmartScreen, QR pairing, external drives, and sleep limits."
date: 2026-12-25
tags: [guide, windows, desktop, photo-backup]
lang: en
draft: false
---

Any 64-bit Windows PC you already own can receive automatic backups from both iPhones (iOS 16 or newer) and Android phones (Android 8.0 or newer) without buying a NAS, setting up Docker, or creating a cloud account. Original photos and videos land inside an ordinary folder you pick on the PC, such as the default `Pictures\P-Pass Library` subfolder or a dedicated folder on an external drive, where they open straight in File Explorer. Keep two boundaries in mind up front: the Windows PC must be powered on and awake while transfers run, and the Windows installer is currently unsigned so SmartScreen displays a prompt on first install.

## Why does SmartScreen say "Windows protected your PC"?

The Windows installer for P-Pass is not code-signed yet, so Windows cannot identify a publisher and SmartScreen shows "Windows protected your PC". Once you have downloaded the installer from the official P-Pass page, follow these two steps:

1. Click **More info** on the SmartScreen window.
2. Confirm the installer name, click **Run anyway**, and proceed through the setup wizard.

If you want to verify the file independently before running it, every release ships with SHA-256 checksums and GitHub Release attestations, and the full source code is published under AGPL-3.0.

## How do you pair an iPhone or Android phone with Windows?

On Windows, P-Pass runs a local background service. Pairing each phone takes one scan and a confirmation code:

1. Open P-Pass on Windows and choose a dedicated destination folder. System directories, top-level personal roots (Desktop, Documents, Downloads, Pictures), cloud-sync folders, bare external drive roots, and mapped network shares are blocked automatically to avoid conflicts; use the default `P-Pass Library` subfolder or create a new subfolder on your target drive.
2. Click **Show pairing QR** on the desktop app.
3. Install and open P-Pass on the phone (find the iPhone link on the official download page), then scan the QR code on the PC screen or enter the pairing code manually.
4. Type the 6-digit code displayed on the phone into the Windows prompt and click **Allow**.

When the phone and PC can reach each other directly, encrypted traffic goes straight between them. When they cannot, data travels through an end-to-end encrypted relay that only forwards encrypted packets and keeps no copy.

## Where do photos land on disk, and can you move them to a bigger drive later?

Uncompressed original files are written into `originals/<device-id>/<year>/<month>/` inside your chosen folder. Meanwhile, the SQLite index, thumbnails, and transfer logs stay on the system drive under `ProgramData`.

Keeping index data separate from originals gives you two practical benefits:

- **External USB drives eject cleanly when idle**: With no active write in progress, the Windows background service holds no open handle inside the photo folder. If the drive is left unplugged, P-Pass pauses backups and shows a missing-library notice instead of wiping the index, then resumes automatically once the drive reconnects.
- **Relocate without re-pairing**: To move to a larger drive later, open desktop Settings and choose **Change library location**. P-Pass pauses backups, copies original files and the `.ppf/` marker with Windows `robocopy`, verifies file sizes, timestamps, and indexed entries, and switches paths. Paired phones stay connected and already backed-up files are never sent a second time.

See the [external drive backup guide](/guides/photo-backup-external-drive/) for full unplug-recovery and relocation steps.

## What happens when the Windows PC is off or asleep?

Your PC needs to stay on and awake whenever phones upload new files, load full originals, or stream videos. While the PC is powered off or asleep, new photos remain on each phone. Once the PC wakes up and reconnects, phones pick up where they left off without duplicating files already on disk.

When the computer is offline, paired phones can still browse cached thumbnails and album lists offline using their local index.

## Do deletions on the phone remove files on Windows?

No. Backup is strictly one-way and additive. Deleting photos in your phone's Photos app, or clearing them via **Free up phone space**, leaves the Windows copies untouched. Conversely, if you delete a file directly from the Windows folder while it remains within your phone's backup range, the phone uploads it again on the next run.

Keep in mind that your chosen PC folder holds the only backup copy. Copy that folder to a second external drive or another computer periodically to protect against a single disk failing.

More details and downloads: [P-Pass home](/), [FAQ](/faq/), [all guides](/guides/).
