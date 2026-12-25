---
title: "Set up low-maintenance photo backup for parents and non-technical family"
description: "Pair parents' iPhones or Android phones to one home Mac or Windows PC with a single QR scan. No accounts or passwords to remember, one-way additive backup, safe 30-day trash cleanup, and clear Android vs iPhone background behavior."
date: 2026-12-25
tags: [guide, family, parents, photo-backup]
lang: en
draft: false
---

One family member can set up P-Pass once on an Apple silicon Mac or a 64-bit Windows PC and pair parents' iPhones (iOS 16 or newer) or Android phones (Android 8.0 or newer) with a single QR scan or 6-digit code. Parents never need to register an account or remember a password. Original photos land in plain per-device folders on the home computer, and every paired phone can browse the shared library. Just keep two practical realities in mind: the home computer needs to be on while transfers run, and Android and iPhone behave differently in the background.

## What do parents have to do after initial setup?

Very little. Someone comfortable with computers handles the initial pairing once:

1. Install P-Pass on the home Mac or Windows PC, pick a folder on internal storage or an external drive, and click **Show pairing QR**.
2. Install P-Pass on the parent's phone (find the iPhone link on the official download page), scan the QR code, or type the pairing code manually.
3. Enter the 6-digit code shown on the phone into the computer window, click **Allow**, and select which albums to include under **Backup range**.

Day-to-day noise stays minimal. Notifications are off by default on a fresh install: successful backups send no alerts, and a single failed item sends no alert either. Alerts appear only when pairing is lost, photo permission changes, or the OS stops background backup. The phone's home screen keeps one standing line showing total items, backed-up count, waiting count, and last success time so anyone can check status at a glance.

## What if someone deletes a photo on their phone or runs out of storage?

Backup is strictly one-way and additive. If a parent accidentally deletes photos in their phone's gallery, the originals saved in the computer folder stay untouched.

When a phone runs low on space, open **Free up phone space** inside P-Pass. Before touching anything, P-Pass queries the home computer directly to confirm each original file exists on disk with matching file size (checking both the still image and motion video clip for Live Photos). Verified copies move to a 30-day system trash instead of disappearing permanently:

- **Conservative defaults**: P-Pass selects items older than 30 days by default (you can switch to 7 days, 90 days, or all backed-up photos), keeps **Protect favorites** turned on, and skips authorized third-party folders.
- **30-day recovery window**: Items move to **Recently Deleted** on iPhone or system **Trash** on Android 11 and newer; empty the system trash when you want space back right away. Android 8 to 10 lacks a system trash API, so one-tap cleanup is intentionally disabled on those versions.
- **iCloud Photos note**: If a parent's iPhone has iCloud Photos enabled, moving items to **Recently Deleted** also removes them from iCloud while leaving the computer copy intact. P-Pass displays a confirmation warning before proceeding.

## How do Android and iPhone differ in background backup?

Because the two operating systems handle background jobs differently, set expectations right after pairing:

- **Android**: Runs automatically in the background on Wi-Fi when battery is not low (mobile data backup stays off by default). Accept the battery whitelist prompt during setup if the system asks, so power-saving features do not stop background transfers. Once configured, connecting to home Wi-Fi handles uploads automatically.
- **iPhone**: Runs actively while P-Pass is open. Turn on **Send in the background** so iOS continues overnight when the phone is plugged into power on Wi-Fi. On iOS 26 or newer, hand-picked sends also keep running in the background with live progress on the Dynamic Island and lock screen. Opening P-Pass occasionally after a trip speeds up any waiting items.

## Can everyone in the family view the shared library?

Yes. Every phone paired to the same home computer shares one library, with no private per-account partition. Use the **All**, **This phone**, and **Family** filters on the **Photos** tab, or group trips and gatherings into **Shared albums** (deleting a shared album removes only the grouping, never the original files).

Remember two upkeep habits:

- **Keep the computer awake for transfers**: While the PC or Mac is off or asleep, new photos remain safely on each phone and catch up once it wakes. Away from home, uploads and browsing work over cellular or external Wi-Fi (direct first, falling back to an end-to-end encrypted relay that stores nothing).
- **Keep a second copy on another disk**: Once old items are cleared from parents' phones, the home computer disk holds the only copy. Copy that library folder to a second external drive periodically.

More details and downloads: [P-Pass home](/), [FAQ](/faq/), [all guides](/guides/).
