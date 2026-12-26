# Tandem

A file manager for iPhone and iPad with two panes, so moving files is one tap. iOS 17 or later.

**Install with AltStore or SideStore:** add the source `https://raw.githubusercontent.com/shotnine/altstore/main/source.json` (all my apps) or `https://raw.githubusercontent.com/shotnine/tandem/main/altstore/source.json` (only this one).

## What it does

- **Two panes.** Select on one side, tap Copy or Move, or drag across. Side by side in landscape and on iPad, stacked in portrait. Moves, renames and deletions can be undone; deleted items stay for 30 days.
- **Your folders.** Its own storage (also visible in Files) plus any folder you add from iCloud Drive or other providers.
- **Archives.** Open zip, tar, tar.gz and gz like folders. Add, rename and remove files inside a zip. Reads AES and old-style encrypted zips, writes AES-256.
- **PDF.** Reorder, rotate, delete, duplicate, insert, extract, split and merge pages, with pdftk's page ranges (`A1-5 Bend-1 C3east`). Forms and FDF, stamps, backgrounds, watermarks, page numbers, signatures, crop, bookmarks, details, attachments, passwords and limits, flatten, compress, uncompress, repair. Pages are copied as they are, never redrawn.
- **Music.** FLAC, Apple Lossless, WAV, AIFF, CAF and AAC. After every lossless conversion both files are decoded and compared sample by sample; a copy that isn't identical is thrown away.
- **Other conversions.** Pictures (JPEG, PNG, HEIC, TIFF, PDF), video (MP4, MOV, sound only), documents to PDF, PDF to pictures or text, CSV, JSON, property lists, Markdown.
- **Metadata.** Song tags and covers, photo date, place, camera and captions, video titles, PDF details, file dates. Several files at once. Sound and pictures aren't compressed again.

It can't write MP3 (iOS has no encoder), and it doesn't open 7z or RAR.

## Building

Made on Linux with [xtool](https://github.com/xtool-org/xtool): `./build.sh`.

- `Sources/TandemCore`: archives, PDF and tags in plain Swift, no dependencies besides zlib.
- `Sources/Tandem`: the app.
- `./check.sh` compares the core with 7z, unzip, tar, qpdf and poppler on Linux. `./check-mac.sh` runs the media code in a macOS virtual machine and compares it with ffmpeg.

MIT licensed.
