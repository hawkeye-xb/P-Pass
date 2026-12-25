---
title: "Back up original iPhone Live Photos and 4K videos to your home computer"
description: "Keep iPhone Live Photos and 4K videos uncompressed in plain folders on a Mac or Windows PC. Learn how LIVE playback works on Android, native save-back and Wi-Fi backfill on iPhone, on-demand video streaming, and iOS background limits."
date: 2026-12-25
tags: [guide, iphone, live-photos, 4k-video]
lang: en
draft: false
---

P-Pass backs up iPhone (iOS 16 or newer) Live Photos and 4K videos as unmodified original files into plain folders on an Apple silicon Mac or a 64-bit Windows PC, with no re-encoding or compression. Both desktop apps and paired Android phones (Android 8.0 or newer) play backed-up Live Photos with a LIVE badge, and videos stream on demand from the computer instead of filling phone storage. One main caveat applies on iOS: because the system restricts background runtime, large 4K videos transfer most reliably while P-Pass stays open or overnight while the iPhone is plugged in on Wi-Fi.

## How are Live Photos stored, played across devices, and saved back?

Each Live Photo saves both its still image (such as `.HEIC`) and its paired `.MOV` motion clip into your chosen computer folder. Inside P-Pass, the two files pair automatically with a **LIVE** badge.

- **Play directly on desktop and Android**: Mac, Windows, and paired Android phones play the Live Photo directly from the library without chat-app compression.
- **Restore native format on iPhone**: Using **Save to phone** on an iPhone writes the item back to the system Photos library as a native Live Photo.
- **Wi-Fi backfill for existing shots**: For older Live Photos whose still images are already on the computer, iPhone automatically backfills missing motion clips when connected to Wi-Fi and the primary backup queue is idle, without touching mobile data.

During **Free up phone space** or **Remove from phone**, P-Pass checks your computer disk for both the still image and the motion video clip. If either part is missing, the Live Photo stays on the phone.

## How can you watch large 4K videos without refilling your phone?

4K videos land bit-for-bit in your chosen computer folder, keeping their original frame rate, codec, and resolution. Double-click any file in Finder or File Explorer to open it with your usual player.

When browsing from another device, you do not have to download gigabytes back onto a phone just to replay a clip:

- **On-demand video streaming**: As long as the home computer is powered on and awake, both desktop and paired phones stream videos on demand over the encrypted link.
- **Save originals only when needed**: When you want to edit or share the full file, load or save the original from the viewer. If the computer is offline, phones can still browse thumbnails and album lists from their local index.
- **Standalone camera app folders**: If a recording app writes 4K footage straight to a folder under "On My iPhone", add that folder in **Backup range** to stream chunks directly without storing a permanent duplicate cache on the phone. See the [local iPhone folder backup guide](/guides/backup-iphone-folders-to-computer/) for setup steps.

## How do iOS background limits affect large 4K uploads?

iOS limits how long apps can transfer large files in the background, so plan large batches around three habits:

1. **Keep P-Pass open for a big initial batch**: When several gigabytes of 4K video are waiting, plugging the phone in and keeping P-Pass in the foreground finishes fastest.
2. **Turn on "Send in the background" for overnight continuation**: With this toggle enabled, leaving the iPhone plugged into power on Wi-Fi lets iOS continue transfers overnight.
3. **Use iOS 26+ live background progress for hand-picked sends**: On iOS 26 or newer, files picked manually keep transferring after you leave the app, with live progress shown on the Dynamic Island and lock screen.

Locking the screen, switching apps, or shutting down the computer mid-upload never wastes finished work. Transfers resume from where they paused once reconnected, without re-sending completed videos.

## What else should you keep in mind?

- **The computer must stay awake**: Uploads, full-original views, and video streams work away from home over Wi-Fi or cellular data (direct first, falling back to an end-to-end encrypted relay that stores nothing), as long as the home computer is on and awake.
- **Wi-Fi only by default**: Mobile data backup stays off unless you turn it on manually, so large 4K clips never surprise you with data usage.
- **One-way backup and second copies**: Deleting a clip on your phone leaves the computer copy intact. Because that disk holds the only backup copy, copy the library folder to a second drive regularly.

More details and downloads: [P-Pass home](/), [FAQ](/faq/), [all guides](/guides/).
