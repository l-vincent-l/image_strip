# ImageStrip

Pure Elixir, zero-dependency metadata stripper for **JPEG**, **PNG**, **WebP**,
and **GIF** images.

`ImageStrip` removes EXIF, XMP, IPTC, comments, and trailing bytes in memory
**without decoding or re-encoding pixels** — no `libvips`, no ImageMagick, no
NIFs. Malformed or truncated structures are rejected rather than returned with
metadata intact.

## What is stripped

- **JPEG:** keeps only structural segments and color/display metadata (`APP0`
  `JFIF` without embedded thumbnail, `APP2` `ICC_PROFILE`, and `APP14` `Adobe`
  color transform), and drops all other `APP0..APP15` segments (EXIF, XMP,
  IPTC, Photoshop, `JFXX`, `MPF`, Kodak `Meta`, `APP11` C2PA/JUMBF, `APP12`
  Ducky/PictureInfo), `COM` comments (including between progressive scans), and
  trailing bytes after `EOI`. Non-default EXIF orientation (`2..8`) is
  preserved in a minimal EXIF segment.
- **PNG:** drops `eXIf`, `tEXt`, `zTXt`, `iTXt`, `tIME`, and `dSIG` chunks,
  plus any bytes after `IEND`.
- **WebP:** drops `EXIF`, `XMP `, and non-standard `XMP\0` chunks, clears their
  flags in `VP8X`, updates the RIFF size, and drops trailing bytes.
- **GIF:** comment extensions, metadata application extensions (such as XMP),
  unknown extensions, and trailing bytes after `0x3B`, while preserving
  animation controls and `NETSCAPE2.0` / `ANIMEXTS1.0` loop extensions.

## Installation

Add `image_strip` to your dependencies in `mix.exs`:

```elixir
def deps do
  [
    {:image_strip, "~> 0.1.0"}
  ]
end
```

## Usage

```elixir
# Auto-detect format from magic bytes and strip metadata
{:ok, clean} = ImageStrip.strip(binary)

# Or detect first and pass the MIME type explicitly
{:ok, content_type} = ImageStrip.detect(binary)
{:ok, clean} = ImageStrip.strip(binary, content_type)
```

## License

MIT — see [LICENSE](LICENSE).
