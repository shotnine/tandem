# Tandem

A file manager for iPhone and iPad with two panes, so moving files is one tap. iOS 17 or later.

**Install with AltStore or SideStore:** add the source `https://raw.githubusercontent.com/shotnine/altstore/main/source.json` (all my apps) or `https://raw.githubusercontent.com/shotnine/tandem/main/altstore/source.json` (only this one).

## What it does

- **Two panes.** Select on one side, tap Copy or Move, or drag across. Side by side in landscape and on iPad, stacked in portrait. Moves, renames and deletions can be undone; deleted items stay for 30 days.
- **Your folders.** Its own storage (also visible in Files) plus any folder you open from iCloud Drive, other apps or other providers. Opened folders stay up to date with the original; copied ones don't.
- **Archives.** Opens everything 7-Zip does like a folder: zip, 7z, rar, tar, gz, xz, bz2, zst, iso, dmg, cab, msi, deb, rpm, wim, disk images and more, split archives and hidden file names included. Add, rename and remove files, or edit a text file, inside zip, 7z, tar (also gz, xz, bz2) and wim. The rest is read only, as in 7-Zip. Makes all of these too, with AES-256 for zip and 7z. Symbolic links inside archives aren't shown.
- **3D models.** Shows STL files with width, depth, height, volume and surface, and measures between two points.
- **PDF.** Reorder, rotate, delete, duplicate, insert, extract, split and merge pages, with pdftk's page ranges (`A1-5 Bend-1 C3east`). Forms and FDF, stamps, backgrounds, watermarks, page numbers, signatures, crop, bookmarks, details, attachments, passwords and limits, flatten, compress, uncompress, repair. Text can be changed, moved and set in other fonts in the page itself, and redaction removes what is under the boxes. Several pages per sheet and printing with a preview. Pages are copied as they are, never redrawn.
- **Music.** FLAC, Apple Lossless, WAV, AIFF, CAF and AAC. After every lossless conversion both files are decoded and compared sample by sample; a copy that isn't identical is thrown away.
- **Other conversions.** Pictures (JPEG, PNG, HEIC, TIFF, PDF), video (MP4, MOV, sound only), documents to PDF, PDF to pictures or text, CSV, JSON, property lists, Markdown.
- **Metadata.** Song tags and covers, photo date, place, camera and captions, video titles, PDF details, file dates. Several files at once. Sound and pictures aren't compressed again.

It can't write MP3 (iOS has no encoder) or RAR (its licence doesn't allow it).

## Building

Made on Linux with [xtool](https://github.com/xtool-org/xtool): `./build.sh`.

- `Sources/TandemCore`: archives, PDF and tags in plain Swift, no dependencies besides zlib.
- `Sources/C7z`: 7-Zip's engine, unchanged, with a small C interface. `./vendor-7zip.sh` updates it.
- `Sources/Tandem`: the app.
- `./check.sh` compares the core with 7z, unzip, tar, qpdf and poppler on Linux. `./check-mac.sh` runs the media and archive code in a macOS virtual machine and compares it with ffmpeg and 7z.

MIT licensed, except `Sources/C7z`: 7-Zip is © Igor Pavlov, GNU LGPL 2.1 or later, with some parts under BSD licences. Its RAR code carries the unRAR restriction: it may not be used to develop a RAR (WinRAR) compatible archiver. The texts are in `Sources/C7z/DOC`.

The bundled fonts Carlito and Caladea are under the SIL Open Font License (`Sources/Tandem/Fonts`).
