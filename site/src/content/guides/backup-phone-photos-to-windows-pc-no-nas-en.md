---
title: "Back up phone photos to a Windows PC without a NAS or Docker"
description: "Set up automatic full-resolution photo and video backup from iPhone and Android to plain folders on a 64-bit Windows PC with no NAS, Docker, or cloud account. Covers SmartScreen, QR pairing, external drives, and sleep limits."
date: 2026-12-25
tags: [guide, windows, desktop, photo-backup]
lang: en
draft: false
---

If you already have a 64-bit Windows PC at home, it can store automatic backups from iPhones and Android phones without dedicated NAS hardware, Docker containers, or a cloud account. Original photos and videos land in an ordinary folder you pick on the PC, such as `Pictures\P-Pass Library`, ready to open directly in File Explorer.

## Passing the Windows SmartScreen prompt

The Windows installer is not code-signed yet, so SmartScreen shows "Windows protected your PC" with an unknown publisher. Download it from the official P-Pass page, click **More info**, verify the installer name, and click **Run anyway** to finish setup.

Every release ships with SHA-256 checksums and GitHub Release attestations if you want to verify the binary before launching it. The source code is also public under AGPL-3.0.

## Choosing a folder and pairing phones

On Windows, P-Pass installs a local background service. During initial setup, choose a dedicated folder for incoming originals. Windows system directories, top-level personal folders (Desktop, Documents, Downloads, Pictures), cloud-sync folders, bare external drive roots, and mapped network shares are rejected to avoid conflicts.

Once the folder is set, click **Show pairing QR** on the PC. Open P-Pass on each phone (the iPhone install link is on the download page), scan the QR code or type the pairing code, then enter the phone's 6-digit code into Windows and click **Allow**. Direct encrypted links are used whenever the two devices can reach each other; otherwise encrypted traffic passes through a relay that stores nothing and cannot read the contents.

## Does an external drive work with Windows?

Yes. Originals are written uncompressed into `originals/<device-id>/<year>/<month>/`, while the SQLite index, thumbnails, and transfer logs stay separate on the system drive under `ProgramData`.

When no file is actively being written, the background service holds no open handle inside the photo folder, so an external USB drive ejects cleanly. If you unplug it or forget to attach it, backups pause with a missing-library notice and your index stays intact until the drive returns. To move to a bigger drive later, open desktop Settings and choose **Change library location**. P-Pass copies originals and the `.ppf/` marker with `robocopy`, verifies sizes, timestamps, and indexed entries, and switches paths. Phones keep their pairing and do not re-upload existing photos.

Full unplug-recovery and relocation steps are in the [external drive backup guide](/guides/photo-backup-external-drive/).

## What happens when the PC is off or you delete photos on a phone?

The PC has to be on and awake while phones upload new shots, load full originals, or stream videos. When the PC is asleep or powered off, new photos stay on the phone and transfer once the connection comes back. Phones can still browse cached thumbnails and album lists offline.

Backup is strictly one-way and additive. Deleting a photo on a phone, or using **Free up phone space**, leaves the Windows copy untouched. Deleting a file only in the Windows folder while it remains inside a phone's backup range means the phone sends it again on the next run. Because that single PC drive holds the only backup copy, copy the photo folder to a second drive periodically.

Windows builds and general answers live on the [P-Pass homepage](/), the [FAQ](/faq/), and the [guides index](/guides/).
