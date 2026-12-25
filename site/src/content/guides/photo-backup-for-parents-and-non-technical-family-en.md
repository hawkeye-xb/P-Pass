---
title: "Set up low-maintenance photo backup for parents and non-technical family"
description: "Pair parents' iPhones or Android phones to one home Mac or Windows PC with a single QR scan. No accounts or passwords to remember, one-way additive backup, safe 30-day trash cleanup, and clear Android vs iPhone background behavior."
date: 2026-12-25
tags: [guide, family, parents, photo-backup]
lang: en
draft: false
---

Setting up photo backup for parents usually breaks down around accounts, password resets, and confusing sync prompts. With P-Pass, one family member installs the desktop app on a Mac or Windows PC at home and pairs each parent's phone once with a QR scan or pairing code. There is no account to create and nothing to sign back into later. Originals land in plain per-device folders on the computer.

## One-time pairing and daily status

Install P-Pass on the home computer, pick a library folder on internal storage or an external drive, and click **Show pairing QR**. Install P-Pass on the parent's phone (find the iPhone link on the official download page), scan the code or enter the pairing code manually, type the phone's 6-digit code into the computer window, and click **Allow**. Then pick the albums to include under **Backup range**.

Notifications stay off by default on a fresh install. Successful backups and isolated failed items send no alerts; the phone only notifies you when pairing is lost, photo permission changes, or the OS stops background backup. One standing status line on the phone's home screen shows total items, backed-up count, waiting count, and the last successful run.

## Android and iPhone background behavior

Android runs automatic backups in the background on Wi-Fi when the battery is not low, with mobile data turned off by default. If the phone asks to exempt P-Pass from battery optimization during setup, allow it once so background runs continue whenever the phone connects to home Wi-Fi.

iPhone backs up while P-Pass is open. Turn on **Send in the background** so iOS continues waiting uploads overnight when the phone is plugged in on Wi-Fi; on iOS 26 or newer, hand-picked sends also keep going after leaving the app with progress on the Dynamic Island and lock screen. After a trip or family event, opening P-Pass once clears any backlog sooner.

## What if a parent deletes photos or runs out of phone storage?

Backup only adds files to the computer. Deleting photos from a phone's gallery never removes the saved copy in the computer folder.

When a phone runs short on storage, use **Free up phone space**. Before removing anything, P-Pass asks the home computer to confirm each original file exists on disk with matching file size (checking both the still image and motion video clip for Live Photos). Verified copies move to a 30-day system trash: **Recently Deleted** on iPhone or **Trash** on Android 11 and newer. Defaults target items older than 30 days (with 7-day, 90-day, and all-backed-up options), keep **Protect favorites** enabled, and skip authorized third-party folders. Android 8 to 10 lacks a system trash API, so one-tap cleanup is disabled there. Empty the system trash when storage is needed right away.

If a parent's iPhone uses iCloud Photos, moving items to **Recently Deleted** removes them from iCloud too while leaving the computer copy untouched; P-Pass prompts for confirmation before moving them.

## Who can see the shared library?

Every phone paired to the same computer shares one library, without private per-account partitions. On the **Photos** tab, family members can filter by **All**, **This phone**, and **Family**, or organize events into **Shared albums** (deleting a shared album removes only references, never the originals).

The home computer needs to stay on and awake for new uploads; while it is off or asleep, photos remain on each phone and catch up once it reconnects. Away from home, transfers and browsing work over cellular or external Wi-Fi (direct first, falling back to an end-to-end encrypted relay that stores nothing). Once old shots are cleared from phones, the computer disk holds the only copy, so copy the library folder to a second external drive periodically.

Platform notes and setup links are available from the [P-Pass homepage](/), the [FAQ](/faq/), and the [guides section](/guides/).
