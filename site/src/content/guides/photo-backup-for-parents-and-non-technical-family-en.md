---
title: "Set up low-maintenance photo backup for parents and non-technical family"
description: "Pair parents' iPhones or Android phones to one home Mac or Windows PC with a single QR scan. No accounts or passwords to remember, one-way additive backup, safe 30-day trash cleanup, and clear Android vs iPhone background behavior."
date: 2026-12-25
tags: [guide, family, parents, photo-backup]
lang: en
draft: false
---

Photo backups set up for parents tend to fail months later when a password expires, storage warnings pile up, or someone tidies up their gallery and accidentally clears the wrong album. P-Pass skips accounts and passwords completely. Pair each phone once to a Mac or Windows PC at home, and new photos keep copying into separate per-device folders on that computer.

## One-time pairing

Install P-Pass on the home computer, pick a library folder on internal storage or an external drive, and click "Show pairing QR". Open P-Pass on the parent's phone, scan the QR code or type the pairing code, enter the phone's 6-digit code back on the computer, and click Allow. Finish by picking which albums belong in "Backup range".

Fresh installs leave notifications turned off. Even if you turn Notifications on in Settings, successful backups and isolated failed items send no alerts; the app speaks up only when pairing is lost, photo permission changes, or the OS halts background backup. On the phone's Backup tab, the top status card shows backed-up and total counts, the last successful run, and how many items are waiting.

## Android and iPhone day-to-day behavior

Android backs up automatically in the background on Wi-Fi when the battery is not low, with mobile data turned off by default. If the phone prompts you to exempt P-Pass from battery optimization during setup, allow it once so uploads continue whenever the phone connects to home Wi-Fi.

On iPhone, backups run while P-Pass is open. Enable "Send in the background" so iOS continues waiting uploads overnight when the phone is charging on Wi-Fi. On iOS 26 or newer, files sent via "Choose from Photos" or "Choose from Files" also keep going after leaving the app, with progress on the Dynamic Island and lock screen. Opening P-Pass once after a trip clears any backlog faster.

## What if a parent deletes photos or runs out of phone storage?

Deleting photos on a phone never deletes the copy stored on the computer. When storage gets tight, open "Free up phone space". P-Pass checks the computer disk first to confirm each original exists with matching file size (checking both the still image and motion video clip for Live Photos), then moves verified phone copies to 30-day system trash: Recently Deleted on iPhone, or Trash on Android 11 and newer. Defaults target items older than 30 days (with 7-day, 90-day, and all-backed-up options), keep "Protect favorites" on, and leave authorized third-party folders alone. Android 8 to 10 lacks a system trash API, so one-tap cleanup is disabled there. Empty the system trash whenever storage is needed immediately.

If iCloud Photos is turned on for a parent's iPhone, moving items to Recently Deleted removes them from iCloud too while the computer copy remains intact; P-Pass prompts for confirmation first. Details on verification and edge cases are in the [safe phone cleanup guide](/guides/delete-phone-photos-keep-computer-copy/). Once older photos are cleared from parents' phones, the computer disk holds the only remaining copy, so copy the library folder to a second external drive periodically.

## Who can see the shared library?

Every phone paired to the same computer shares one library, without private per-account partitions. On the Gallery tab on the phone, filter by All, This phone, or Family, or group events into Shared albums (deleting a shared album removes only references, never the originals). The home computer needs to stay on and awake for new uploads; while it is off or asleep, photos remain on each phone until the next connection.
