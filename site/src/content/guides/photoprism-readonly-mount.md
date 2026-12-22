---
title: 把 P-Pass 照片库只读挂载给 PhotoPrism 使用
description: "用 Docker 把 P-Pass 照片库以只读方式挂进 PhotoPrism 的 /photoprism/originals，不占双倍空间、不误扫 .ppf/ 隐藏目录，HEIC 加同名 MOV 实况照片也能自动配对识别。"
date: 2026-12-22
tags: [指南, PhotoPrism, Docker, 只读挂载]
lang: zh
draft: false
---

P-Pass 备份下来的原始照片和视频直接放在普通文件夹里。你可以用 Docker 以只读模式（`:ro`）把它挂进 PhotoPrism 的 `/photoprism/originals`，不用复制第二份照片，也不用自己写 `.ppignore`。把 PhotoPrism 的 `storage` 目录单独放在照片库外面后，索引数据库、缩略图和侧车文件都写在那边，P-Pass 原照片库不会被改动。

## 三步跑起来

先在 P-Pass 照片库外面建一个空目录（用来放 PhotoPrism 自己的数据），再启动容器并跑一次索引：

```bash
docker run -d \
  --name ppass-photoprism \
  -p 2342:2342 \
  -e PHOTOPRISM_DATABASE_DRIVER=sqlite \
  -e PHOTOPRISM_ADMIN_USER=admin \
  -e PHOTOPRISM_ADMIN_PASSWORD='<你的强密码>' \
  -e PHOTOPRISM_READONLY=true \
  -v '<P-Pass照片库路径>:/photoprism/originals:ro' \
  -v '<PhotoPrism数据目录>:/photoprism/storage' \
  photoprism/photoprism:latest

docker exec ppass-photoprism photoprism index
```

打开 `http://localhost:2342` 就能看到照片。不想让容器看到 `.ppf/` 目录的话，把挂载源路径改成 `<P-Pass照片库路径>/originals` 也可以。

## 用 Docker Compose 常驻运行与定时索引

长期运行的话，可以把同样的挂载写进 `compose.yml`，并打开定时索引：

```yaml
services:
  photoprism:
    image: photoprism/photoprism:latest
    ports:
      - "2342:2342"
    environment:
      PHOTOPRISM_DATABASE_DRIVER: sqlite
      PHOTOPRISM_ADMIN_USER: admin
      PHOTOPRISM_ADMIN_PASSWORD: "<你的强密码>"
      PHOTOPRISM_READONLY: "true"
      PHOTOPRISM_INDEX_SCHEDULE: "@every 3h"
    volumes:
      - "<P-Pass照片库路径>:/photoprism/originals:ro"
      - "<PhotoPrism数据目录>:/photoprism/storage"
```

注意：`PHOTOPRISM_AUTO_INDEX` 只在通过 WebDAV 上传时触发。P-Pass 是直接把原文件写进文件夹，需要用 `PHOTOPRISM_INDEX_SCHEDULE`（cron 或 `@every 3h` 这类写法）定期扫描，或者在新增备份后手动执行 `docker exec ppass-photoprism photoprism index`。

## 常见问题

- **`.ppf/` 里的缓存图和临时文件会被误扫吗？**
  不会。PhotoPrism 默认跳过点开头的隐藏目录和点开头临时文件，不用额外配忽略规则。
- **HEIC 和实况照片（Live Photo）能正常识别吗？**
  可以。同名 `IMG_xxxx.HEIC` 和 `IMG_xxxx.MOV` 会被 PhotoPrism 自动叠成一条实况照片记录；视频和 HEIC 转换出来的预览图也都写在独立的 `storage` 目录里，不会回写原照片库。
- **后续手机新备份了照片怎么办？**
  配置了 `PHOTOPRISM_INDEX_SCHEDULE` 会按周期自动补扫，也可以手动跑 `docker exec ppass-photoprism photoprism index`。它只会处理新增文件，不会重复入库。
- **会改动原来的照片库吗？**
  加了 `:ro` 挂载后，容器对原目录只有读权限。日常使用建议同时保留 `PHOTOPRISM_READONLY=true`，免得网页上点出无法保存的编辑按钮。

## 现在的边界

- 文件夹相册里会直接显示 64 位设备 ID 目录名（P-Pass 的原图按设备 ID / 年 / 月存放）。
- PhotoPrism 不会读取 P-Pass 的 `.ppf/albums.json` 虚拟相册，这部分相册关系只在 P-Pass 内生效。
- 缺少拍摄信息（EXIF）的部分图片或截图，默认会先放进 PhotoPrism 的 Review 队列，确认后才会出现在主照片墙。

更多通用问题与各平台安装入口见 [P-Pass 官网](https://p-pass.hawkeye-xb.com) 与 [常见问题](https://p-pass.hawkeye-xb.com/faq/)。
