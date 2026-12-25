---
title: "Back up original iPhone Live Photos and 4K videos to your home computer"
description: "Keep iPhone Live Photos and 4K videos uncompressed in plain folders on a Mac or Windows PC. Learn how LIVE playback works on Android, native save-back and Wi-Fi backfill on iPhone, on-demand video streaming, and iOS background limits."
date: 2026-12-25
tags: [guide, iphone, live-photos, 4k-video]
lang: en
draft: false
---

P-Pass copies iPhone Live Photos and 4K videos straight into ordinary folders on a Mac or Windows PC at home without re-encoding or compressing them. Once stored on the computer, paired desktop and Android apps can play Live Photos directly, and videos stream on demand so you do not have to pull multi-gigabyte clips back onto a phone just to watch them.

## Live Photos across Mac, Windows, iPhone, and Android

Each Live Photo keeps both its still image (such as `.HEIC`) and its paired `.MOV` motion clip on disk, and P-Pass pairs them automatically behind a **LIVE** badge. Mac, Windows, and paired Android phones play those Live Photos straight from the library without sending them through chat apps.

Saving a backed-up item back to an iPhone with **Save to phone** restores the native Live Photo format. For older shots whose still images reached your computer earlier, iPhone backfills missing motion clips automatically over Wi-Fi while the main backup queue is idle, leaving mobile data untouched. When **Free up phone space** or **Remove from phone** runs, P-Pass checks your computer disk for both the still image and the motion clip and skips any Live Photo missing either part.

## Storing and streaming 4K video

4K videos are saved bit-for-bit in your chosen computer folder with their original frame rate, codec, and resolution intact, ready to open in Finder or File Explorer. When the home computer is awake, desktop and paired phones stream videos on demand over the encrypted connection, and you only fetch or save back the full original when you want to edit or share it. While the computer is offline, cached thumbnails and album lists remain browsable on each phone.

External camera apps often write 4K footage into folders under "On My iPhone". Adding that folder in **Backup range** lets P-Pass read and send files straight from the source directory without keeping a duplicate copy inside the app. Step-by-step setup is covered in the [local iPhone folder backup guide](/guides/backup-iphone-folders-to-computer/).

## How do iOS background limits affect large 4K transfers?

iOS restricts how long apps may stay active in the background, so multi-gigabyte uploads behave differently on iPhone than on Android:

1. For a large initial backlog of 4K clips, plug the phone in and leave P-Pass open in the foreground.
2. Turn on **Send in the background** so iOS can continue waiting transfers overnight when the iPhone is plugged in on Wi-Fi.
3. On iOS 26 or newer, hand-picked sends keep running after you leave the app, with live progress on the Dynamic Island and lock screen.

Locking the screen, switching apps, or shutting down the computer pauses the transfer without discarding completed files; it picks up where it stopped once reconnected. Mobile data backup stays off by default, and remote transfers or streams work whenever the home computer stays awake (direct link first, falling back to an end-to-end encrypted relay that stores nothing). Deleting clips on your phone leaves computer originals untouched, so copy the library folder to a second drive periodically.

Check supported systems and download options on the [P-Pass homepage](/), or browse the [FAQ](/faq/) and [all guides](/guides/).
