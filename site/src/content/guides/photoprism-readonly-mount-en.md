---
title: "Mount a P-Pass photo library read-only in PhotoPrism"
description: "Mount a P-Pass photo library into PhotoPrism at /photoprism/originals in read-only Docker mode without duplicating files or scanning .ppf/ metadata. Matching HEIC and MOV Live Photos stack automatically."
date: 2026-12-22
tags: [guide, photoprism, docker, readonly]
lang: en
draft: false
---

P-Pass saves your original photos and videos into plain folders on disk. You can mount that folder into PhotoPrism's `/photoprism/originals` in Docker read-only mode (`:ro`) without copying a second set of files or writing a `.ppignore` file. With PhotoPrism's `storage` directory kept outside the library, its index database, thumbnails, and sidecar files stay in `storage` and your P-Pass folder remains untouched.

## Quick start

Create an empty directory outside your P-Pass library for PhotoPrism's own data, start the container, and run the first index:

```bash
docker run -d \
  --name ppass-photoprism \
  -p 2342:2342 \
  -e PHOTOPRISM_DATABASE_DRIVER=sqlite \
  -e PHOTOPRISM_ADMIN_USER=admin \
  -e PHOTOPRISM_ADMIN_PASSWORD='<strong-password>' \
  -e PHOTOPRISM_READONLY=true \
  -v '<ppass-library-path>:/photoprism/originals:ro' \
  -v '<photoprism-storage-path>:/photoprism/storage' \
  photoprism/photoprism:latest

docker exec ppass-photoprism photoprism index
```

Open `http://localhost:2342` to browse your library. If you would rather not expose `.ppf/` to the container at all, mount `<ppass-library-path>/originals` instead.

## Running with Docker Compose and scheduled indexing

For a long-running setup, put the same mounts in `compose.yml` and enable scheduled indexing:

```yaml
services:
  photoprism:
    image: photoprism/photoprism:latest
    ports:
      - "2342:2342"
    environment:
      PHOTOPRISM_DATABASE_DRIVER: sqlite
      PHOTOPRISM_ADMIN_USER: admin
      PHOTOPRISM_ADMIN_PASSWORD: "<strong-password>"
      PHOTOPRISM_READONLY: "true"
      PHOTOPRISM_INDEX_SCHEDULE: "@every 3h"
    volumes:
      - "<ppass-library-path>:/photoprism/originals:ro"
      - "<photoprism-storage-path>:/photoprism/storage"
```

Note that `PHOTOPRISM_AUTO_INDEX` only triggers after WebDAV uploads. Because P-Pass writes directly to the folder, use `PHOTOPRISM_INDEX_SCHEDULE` (cron syntax or `@every 3h`) for periodic scans, or run `docker exec ppass-photoprism photoprism index` manually after new backups arrive.

## Common questions

- **Will `.ppf/` cache images or temp files get indexed?**
  No. PhotoPrism skips dot-prefixed hidden directories and temporary files by default, so no ignore file is needed.
- **Do HEIC files and Live Photos work?**
  Yes. Matching `IMG_xxxx.HEIC` and `IMG_xxxx.MOV` pairs stack automatically as Live Photos in PhotoPrism. Converted previews for HEIC and video files go into the separate `storage` directory without writing back to your originals.
- **How do new phone backups show up?**
  If `PHOTOPRISM_INDEX_SCHEDULE` is set, PhotoPrism picks them up on the next run. You can also run `docker exec ppass-photoprism photoprism index` anytime; only new files are processed and nothing is duplicated.
- **Can PhotoPrism modify my P-Pass folder?**
  With `:ro` on the mount, the container only has read access to your originals. Keep `PHOTOPRISM_READONLY=true` as well so the web UI hides edit actions that cannot save.

## Current limitations

- Folder albums show the 64-character hex device ID folder names (P-Pass stores originals under `<device-id>/<year>/<month>/`).
- PhotoPrism does not read P-Pass virtual albums from `.ppf/albums.json`; those remain inside P-Pass.
- Images missing EXIF capture metadata (such as some screenshots or exported graphics) may land in PhotoPrism's Review queue until approved before appearing in the main Browse grid.

For general questions and download links across all platforms, see the [P-Pass homepage](https://p-pass.hawkeye-xb.com) and [FAQ](https://p-pass.hawkeye-xb.com/faq/).
