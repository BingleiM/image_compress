# image_compress

A dependency-free macOS command-line tool for resizing images and writing
losslessly encoded PNG or TIFF files.

The image is scaled proportionally to fit an exact-size transparent canvas.
Changing pixel dimensions necessarily discards or interpolates pixels; the
"lossless" guarantee applies to the output encoding, not to resizing itself.

## Requirements

- macOS
- Swift (included with Xcode or the Command Line Tools)

## Usage

```bash
./image-compress.swift \
  --size 200x200 \
  --format png \
  --output ./compressed \
  ./images
```

`INPUT` may be one regular image file or one directory. Directory input scans
only its top-level regular files; hidden files, subdirectories, and symbolic
links are skipped.

```text
--size WIDTHxHEIGHT  Exact output canvas size
--format png|tiff    Lossless output format
--output DIR         Output directory
--overwrite          Replace existing output files
--no-upscale         Do not enlarge small source images
```

Run `./image-compress.swift --help` for the complete command reference.

## Behavior

- Preserves aspect ratio and adds transparent padding.
- Uses lossless PNG encoding or LZW-compressed TIFF encoding.
- Preserves RGB color profiles and up to 16-bit component precision.
- Normalizes image orientation and strips unrelated metadata.
- Rejects animated and multi-page images instead of silently dropping frames.
- Continues after per-file failures, prints a failure summary, and exits nonzero.
- Refuses filename collisions and existing outputs unless `--overwrite` is set.
