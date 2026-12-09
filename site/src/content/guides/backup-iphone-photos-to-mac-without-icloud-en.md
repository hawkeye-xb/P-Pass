---
title: How to back up iPhone photos to a Mac without iCloud
description: "Back up full-resolution iPhone photos, videos, and Live Photos to a plain folder on your Mac over local Wi-Fi, with no cloud server or account."
date: 2026-12-09
tags: [guide, iphone, mac, icloud, backup]
lang: en
draft: false
---

When iPhone storage fills up, iCloud Photos is the default path for most people. It keeps libraries synced across Apple devices automatically and does not require a home computer to stay powered on. If you prefer keeping full-resolution copies on a Mac you already own instead of expanding a monthly cloud plan, local backup is a practical alternative.

macOS already includes cable import via Image Capture, the Photos app (which manages originals inside a `.photoslibrary` package), and AirDrop for manual batches. P-Pass focuses on a narrower workflow: pairing an iPhone with an Apple silicon Mac once over Wi-Fi so photos and videos copy straight into an ordinary Finder folder.

Download: [P-Pass on the App Store (iPhone)](https://apps.apple.com/app/id6822143047) · [P-Pass for Mac](https://p-pass.hawkeye-xb.com/)

## What lands on your Mac

P-Pass writes full-resolution files into whichever folder you choose on your Mac or an attached external drive:

- Original HEIC, JPEG, 4K video, and paired Live Photo files open directly in Finder or any standard viewer.
- Transfers run directly between your iPhone and Mac with end-to-end encryption, with no cloud storage server or account registration.
- Backup is append-only. Deleting a photo on your iPhone later leaves the saved copy on your Mac untouched.

## Setup in three steps (iPhone + Apple silicon Mac)

1. Install the signed and notarized `.dmg` from [p-pass.hawkeye-xb.com](https://p-pass.hawkeye-xb.com/), move P-Pass into Applications, and select the destination folder on your Mac.
2. Install [P-Pass on your iPhone](https://apps.apple.com/app/id6822143047), scan the QR code shown on the Mac, and enter the 6-digit confirmation code on the computer.
3. Select the Photos albums (or local "On My iPhone" folders) to back up, along with a start date if you only want recent items.

Backups run continuously while P-Pass is open on your iPhone. With background continuation enabled, iOS schedules additional transfer time after you leave the app, and each session resumes where the previous one stopped. Other phones paired with the same Mac can browse the shared timeline and save originals back to their own Photos library.

## Using P-Pass alongside iCloud Photos

If **Optimize iPhone Storage** is turned on in iCloud Photos, P-Pass requests each full-size original from Apple during backup, writes it to your Mac, and clears the temporary copy from the phone. Once your Mac folder holds the full set of originals and you have copied that folder to a second drive, you can decide how much cloud storage you still want to keep.

## Keeping a second copy

A single computer drive can fail. Because P-Pass stores ordinary files in a standard folder, copying that folder to an external USB drive or including it in Time Machine gives you a straightforward second copy.

Download links and documentation: [P-Pass on the App Store](https://apps.apple.com/app/id6822143047) · [p-pass.hawkeye-xb.com](https://p-pass.hawkeye-xb.com/)
