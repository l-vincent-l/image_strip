defmodule ImageStrip do
  @moduledoc """
  Lossless metadata stripper for JPEG, PNG, WebP, and GIF images in pure Elixir.

  `ImageStrip` removes metadata segments and chunks in memory without decoding
  or re-encoding pixels:

    * **JPEG:** keeps only structural segments and color/display metadata
      (`APP0` `JFIF` without embedded thumbnail, `APP2` `ICC_PROFILE`, and
      `APP14` `Adobe` color transform), drops all other `APP0..APP15` segments
      (EXIF, XMP, IPTC, Photoshop, `JFXX`, Canon CIFF, `MPF`, Kodak `Meta`,
      `APP11` C2PA/JUMBF, `APP12` Ducky/PictureInfo), `COM` comments (including
      between progressive scans), and trailing bytes after `EOI`. Non-default
      EXIF orientation (`2..8`) is preserved in a minimal EXIF segment.
    * **PNG:** drops `eXIf`, `tEXt`, `zTXt`, `iTXt`, `tIME`, and `dSIG` chunks,
      and any trailing bytes after `IEND`.
    * **WebP:** drops `EXIF`, `XMP `, and non-standard `XMP\\0` chunks, clears
      their flags in `VP8X`, updates the RIFF container size, and drops trailing
      bytes.
    * **GIF:** drops comment extensions, metadata application extensions (such
      as XMP), unknown extensions, and trailing bytes after the trailer
      (`0x3B`), while keeping animation controls and `NETSCAPE2.0` /
      `ANIMEXTS1.0` loop extensions.

  Any image whose structure is malformed or truncated is refused with
  `{:error, :unsupported_type}` rather than returned with its metadata intact.
  """

  import Bitwise

  @type content_type :: String.t()

  @png_signature <<0x89, "PNG", 0x0D, 0x0A, 0x1A, 0x0A>>

  @doc """
  Detects the image MIME type from magic bytes.

  Supports `"image/png"`, `"image/jpeg"`, `"image/gif"`, and `"image/webp"`.

  ## Examples

      iex> ImageStrip.detect(<<0x89, "PNG", 0x0D, 0x0A, 0x1A, 0x0A, 0, 0>>)
      {:ok, "image/png"}

      iex> ImageStrip.detect(<<0xFF, 0xD8, 0xFF, 0xE0>>)
      {:ok, "image/jpeg"}

      iex> ImageStrip.detect("<svg></svg>")
      {:error, :unsupported_type}
  """
  @spec detect(binary()) :: {:ok, content_type()} | {:error, :unsupported_type}
  def detect(<<@png_signature, _::binary>>), do: {:ok, "image/png"}
  def detect(<<0xFF, 0xD8, 0xFF, _::binary>>), do: {:ok, "image/jpeg"}
  def detect(<<"GIF8", v, "a", _::binary>>) when v in [?7, ?9], do: {:ok, "image/gif"}
  def detect(<<"RIFF", _size::32, "WEBP", _::binary>>), do: {:ok, "image/webp"}
  def detect(_data), do: {:error, :unsupported_type}

  @doc """
  Detects the format of `data` from its magic bytes and strips its metadata.

  Returns `{:ok, stripped_binary}` or `{:error, :unsupported_type}`.

  ## Examples

      iex> jpeg = <<0xFF, 0xD8, 0xFF, 0xFE, 0, 6, "note", 0xFF, 0xDA, 0, 2, "scan", 0xFF, 0xD9>>
      iex> ImageStrip.strip(jpeg)
      {:ok, <<0xFF, 0xD8, 0xFF, 0xDA, 0, 2, "scan", 0xFF, 0xD9>>}

      iex> ImageStrip.strip("not an image")
      {:error, :unsupported_type}
  """
  @spec strip(binary()) :: {:ok, binary()} | {:error, :unsupported_type}
  def strip(data) do
    with {:ok, content_type} <- detect(data) do
      strip(data, content_type)
    end
  end

  @doc """
  Strips metadata from `data` according to the given `content_type`.

  Returns `{:ok, stripped_binary}` or `{:error, :unsupported_type}`.

  ## Examples

      iex> jpeg = <<0xFF, 0xD8, 0xFF, 0xFE, 0, 6, "note", 0xFF, 0xDA, 0, 2, "scan", 0xFF, 0xD9>>
      iex> ImageStrip.strip(jpeg, "image/jpeg")
      {:ok, <<0xFF, 0xD8, 0xFF, 0xDA, 0, 2, "scan", 0xFF, 0xD9>>}

      iex> ImageStrip.strip("<svg/>", "image/svg+xml")
      {:error, :unsupported_type}
  """
  @spec strip(binary(), content_type()) :: {:ok, binary()} | {:error, :unsupported_type}
  def strip(data, "image/jpeg") when is_binary(data), do: strip_jpeg(data)
  def strip(data, "image/png") when is_binary(data), do: strip_png(data)
  def strip(data, "image/webp") when is_binary(data), do: strip_webp(data)
  def strip(data, "image/gif") when is_binary(data), do: strip_gif(data)
  def strip(_data, _content_type), do: {:error, :unsupported_type}

  ## JPEG

  defp strip_jpeg(<<0xFF, 0xD8, rest::binary>>) do
    case jpeg_segments(rest, [], false) do
      {:ok, iodata} -> {:ok, IO.iodata_to_binary([<<0xFF, 0xD8>> | iodata])}
      :error -> {:error, :unsupported_type}
    end
  end

  defp strip_jpeg(_data), do: {:error, :unsupported_type}

  # `oriented?`: the minimal EXIF has been written, or there was none to keep.
  # Skip any run of 0xFF fill bytes before a marker in one linear pass without
  # copying the remaining suffix.
  defp jpeg_segments(<<0xFF, 0xFF, _::binary>> = data, acc, oriented?) do
    marker_pos = skip_ff_fill(data, 2)

    if marker_pos >= byte_size(data) do
      :error
    else
      # Leave the single 0xFF immediately preceding the marker byte.
      rest = binary_part(data, marker_pos - 1, byte_size(data) - (marker_pos - 1))
      jpeg_segments(rest, acc, oriented?)
    end
  end

  # End of image: anything following EOI is dropped.
  defp jpeg_segments(<<0xFF, 0xD9, _trailing::binary>>, acc, _oriented?),
    do: {:ok, Enum.reverse([<<0xFF, 0xD9>> | acc])}

  # Start of scan: keep the SOS header and its entropy-coded data, then resume
  # parsing markers (progressive JPEGs have multiple scans and may carry
  # metadata between them, or trailing bytes after EOI).
  defp jpeg_segments(<<0xFF, 0xDA, length::16, rest::binary>>, acc, oriented?)
       when length >= 2 and byte_size(rest) >= length - 2 do
    <<header::binary-size(^length - 2), scan_rest::binary>> = rest

    case jpeg_scan(scan_rest, 0) do
      {:ok, scan_data, after_scan} ->
        jpeg_segments(
          after_scan,
          [scan_data, <<0xFF, 0xDA, length::16, header::binary>> | acc],
          oriented?
        )

      :error ->
        :error
    end
  end

  # Markers without length
  defp jpeg_segments(<<0xFF, marker, rest::binary>>, acc, oriented?)
       when marker == 0x01 or marker in 0xD0..0xD7,
       do: jpeg_segments(rest, [<<0xFF, marker>> | acc], oriented?)

  defp jpeg_segments(<<0xFF, marker, length::16, rest::binary>>, acc, oriented?)
       when length >= 2 and byte_size(rest) >= length - 2 do
    <<payload::binary-size(^length - 2), rest::binary>> = rest

    case filter_jpeg_segment(marker, length, payload, oriented?) do
      {:keep, segment, oriented?} -> jpeg_segments(rest, [segment | acc], oriented?)
      {:drop, oriented?} -> jpeg_segments(rest, acc, oriented?)
    end
  end

  defp jpeg_segments(_data, _acc, _oriented?), do: :error

  # Allowlist APP0..APP15 segments: keep only JFIF (without embedded thumbnail),
  # ICC_PROFILE (APP2), Adobe color transform (APP14), and a minimal EXIF
  # orientation segment from the first APP1 Exif payload. Drop all other APPn
  # segments (EXIF, XMP, IPTC, JFXX, MPF, Meta, Ducky, C2PA, etc.) and COM.
  defp filter_jpeg_segment(0xE0, _length, <<"JFIF", 0, header::binary-7, _::binary>>, oriented?) do
    payload = <<"JFIF", 0, header::binary, 0, 0>>
    {:keep, <<0xFF, 0xE0, byte_size(payload) + 2::16, payload::binary>>, oriented?}
  end

  defp filter_jpeg_segment(0xE1, _length, <<"Exif", 0, 0, tiff::binary>>, false) do
    case orientation_segment(tiff) do
      [] -> {:drop, true}
      segment -> {:keep, segment, true}
    end
  end

  defp filter_jpeg_segment(0xE2, length, <<"ICC_PROFILE", 0, _::binary>> = payload, oriented?),
    do: {:keep, <<0xFF, 0xE2, length::16, payload::binary>>, oriented?}

  defp filter_jpeg_segment(0xEE, length, <<"Adobe", 0, _::binary>> = payload, oriented?),
    do: {:keep, <<0xFF, 0xEE, length::16, payload::binary>>, oriented?}

  defp filter_jpeg_segment(marker, _length, _payload, oriented?)
       when marker in 0xE0..0xEF or marker == 0xFE,
       do: {:drop, oriented?}

  defp filter_jpeg_segment(marker, length, payload, oriented?),
    do: {:keep, <<0xFF, marker, length::16, payload::binary>>, oriented?}

  # Finds the next non-stuffed, non-restart marker ending an entropy scan.
  defp jpeg_scan(data, pos) when pos < byte_size(data) do
    case :binary.match(data, <<0xFF>>, scope: {pos, byte_size(data) - pos}) do
      :nomatch -> :error
      {ff_pos, 1} -> jpeg_scan_marker(data, ff_pos, skip_ff_fill(data, ff_pos + 1))
    end
  end

  defp jpeg_scan(_data, _pos), do: :error

  defp jpeg_scan_marker(data, _ff_pos, marker_pos) when marker_pos >= byte_size(data),
    do: :error

  defp jpeg_scan_marker(data, ff_pos, marker_pos) do
    marker = :binary.at(data, marker_pos)

    if marker == 0x00 or marker in 0xD0..0xD7 do
      jpeg_scan(data, marker_pos + 1)
    else
      # Start after_scan at the last 0xFF directly before `marker` so
      # jpeg_segments/3 never re-walks fill bytes.
      marker_start = marker_pos - 1

      {:ok, binary_part(data, 0, ff_pos),
       binary_part(data, marker_start, byte_size(data) - marker_start)}
    end
  end

  defp skip_ff_fill(data, pos) when pos < byte_size(data) do
    if :binary.at(data, pos) == 0xFF, do: skip_ff_fill(data, pos + 1), else: pos
  end

  defp skip_ff_fill(_data, pos), do: pos

  # An EXIF holding the orientation only, or nothing when it is the default.
  defp orientation_segment(tiff) do
    case orientation(tiff) do
      orientation when orientation in 2..8 ->
        payload =
          <<"Exif", 0, 0, "MM", 42::16, 8::32, 1::16, 0x0112::16, 3::16, 1::32, orientation::16,
            0::16, 0::32>>

        <<0xFF, 0xE1, byte_size(payload) + 2::16, payload::binary>>

      _ ->
        []
    end
  end

  # The orientation tag (0x0112) of the first IFD of a TIFF header, or nil.
  defp orientation(<<"II", 42::little-16, ifd::little-32, _::binary>> = tiff),
    do: ifd_orientation(tiff, ifd, :little)

  defp orientation(<<"MM", 42::big-16, ifd::big-32, _::binary>> = tiff),
    do: ifd_orientation(tiff, ifd, :big)

  defp orientation(_tiff), do: nil

  defp ifd_orientation(tiff, ifd, endian) when byte_size(tiff) >= ifd + 2 do
    <<_::binary-size(^ifd), count::binary-2, entries::binary>> = tiff
    count = uint16(count, endian)

    entries
    |> binary_part(0, min(count * 12, div(byte_size(entries), 12) * 12))
    |> chunk_every(12)
    |> Enum.find_value(fn <<tag::binary-2, type::binary-2, _count::binary-4, value::binary-2,
                            _::binary-2>> ->
      if uint16(tag, endian) == 0x0112 and uint16(type, endian) == 3,
        do: uint16(value, endian)
    end)
  end

  defp ifd_orientation(_tiff, _ifd, _endian), do: nil

  defp uint16(<<value::little-16>>, :little), do: value
  defp uint16(<<value::big-16>>, :big), do: value

  defp chunk_every(<<>>, _size), do: []

  defp chunk_every(binary, size) do
    <<chunk::binary-size(^size), rest::binary>> = binary
    [chunk | chunk_every(rest, size)]
  end

  ## PNG

  @png_dropped ["eXIf", "tEXt", "zTXt", "iTXt", "tIME", "dSIG"]

  defp strip_png(<<@png_signature, rest::binary>>) do
    case png_chunks(rest, []) do
      {:ok, iodata} -> {:ok, IO.iodata_to_binary([@png_signature | iodata])}
      :error -> {:error, :unsupported_type}
    end
  end

  defp strip_png(_data), do: {:error, :unsupported_type}

  defp png_chunks(<<length::32, type::binary-4, rest::binary>>, acc)
       when byte_size(rest) >= length + 4 do
    <<data::binary-size(^length), crc::binary-4, rest::binary>> = rest
    chunk = <<length::32, type::binary, data::binary, crc::binary>>

    cond do
      # Anything after the end is dropped
      type == "IEND" -> {:ok, Enum.reverse([chunk | acc])}
      type in @png_dropped -> png_chunks(rest, acc)
      true -> png_chunks(rest, [chunk | acc])
    end
  end

  defp png_chunks(_data, _acc), do: :error

  ## WebP

  @webp_dropped ["EXIF", "XMP ", <<"XMP", 0>>]
  # The EXIF and XMP flags of VP8X
  @vp8x_metadata 0x08 ||| 0x04

  defp strip_webp(<<"RIFF", size::little-32, "WEBP", rest::binary>>)
       when size >= 4 and byte_size(rest) >= size - 4 do
    case webp_chunks(binary_part(rest, 0, size - 4), []) do
      {:ok, iodata} ->
        body = IO.iodata_to_binary(iodata)
        {:ok, <<"RIFF", byte_size(body) + 4::little-32, "WEBP", body::binary>>}

      :error ->
        {:error, :unsupported_type}
    end
  end

  defp strip_webp(_data), do: {:error, :unsupported_type}

  defp webp_chunks(<<>>, acc), do: {:ok, Enum.reverse(acc)}

  defp webp_chunks(<<fourcc::binary-4, length::little-32, rest::binary>>, acc)
       when byte_size(rest) >= length do
    <<data::binary-size(^length), rest::binary>> = rest
    padding = if rem(length, 2) == 1 and byte_size(rest) > 0, do: 1, else: 0
    <<_::binary-size(^padding), rest::binary>> = rest

    if fourcc in @webp_dropped do
      webp_chunks(rest, acc)
    else
      data = if fourcc == "VP8X", do: clear_vp8x_flags(data), else: data
      pad = if rem(length, 2) == 1, do: <<0>>, else: <<>>
      webp_chunks(rest, [[fourcc, <<length::little-32>>, data, pad] | acc])
    end
  end

  defp webp_chunks(_data, _acc), do: :error

  defp clear_vp8x_flags(<<flags, rest::binary>>),
    do: <<flags &&& bnot(@vp8x_metadata) &&& 0xFF, rest::binary>>

  defp clear_vp8x_flags(data), do: data

  ## GIF

  @gif_kept_apps ["NETSCAPE2.0", "ANIMEXTS1.0"]

  defp strip_gif(<<header::binary-6, lsd::binary-7, rest::binary>>)
       when header in ["GIF87a", "GIF89a"] do
    <<_w::16, _h::16, packed, _bg, _aspect>> = lsd
    gct_size = gif_color_table_size(packed)

    if byte_size(rest) >= gct_size do
      <<gct::binary-size(^gct_size), blocks::binary>> = rest

      case gif_blocks(blocks, [gct, lsd, header]) do
        {:ok, iodata} -> {:ok, IO.iodata_to_binary(iodata)}
        :error -> {:error, :unsupported_type}
      end
    else
      {:error, :unsupported_type}
    end
  end

  defp strip_gif(_data), do: {:error, :unsupported_type}

  # Trailer: anything after 0x3B is dropped.
  defp gif_blocks(<<0x3B, _trailing::binary>>, acc), do: {:ok, Enum.reverse([<<0x3B>> | acc])}

  # Image descriptor + optional local color table + LZW image data.
  defp gif_blocks(<<0x2C, desc::binary-9, rest::binary>>, acc) do
    <<_left::16, _top::16, _w::16, _h::16, packed>> = desc
    lct_size = gif_color_table_size(packed)

    if byte_size(rest) >= lct_size + 1 do
      <<lct::binary-size(^lct_size), lzw_min, sub_blocks::binary>> = rest

      case gif_sub_blocks(sub_blocks, []) do
        {:ok, sub_iodata, rest} ->
          gif_blocks(rest, [sub_iodata, <<lzw_min>>, lct, desc, <<0x2C>> | acc])

        :error ->
          :error
      end
    else
      :error
    end
  end

  # Comment extension: dropped.
  defp gif_blocks(<<0x21, 0xFE, rest::binary>>, acc) do
    case gif_sub_blocks(rest, []) do
      {:ok, _dropped, rest} -> gif_blocks(rest, acc)
      :error -> :error
    end
  end

  # Application extension: keep animation loop extensions only, drop XMP and others.
  defp gif_blocks(<<0x21, 0xFF, 11, app_id::binary-11, rest::binary>>, acc) do
    case gif_sub_blocks(rest, []) do
      {:ok, sub_iodata, rest} ->
        acc =
          if app_id in @gif_kept_apps do
            [sub_iodata, app_id, <<0x21, 0xFF, 11>> | acc]
          else
            acc
          end

        gif_blocks(rest, acc)

      :error ->
        :error
    end
  end

  # Graphic Control (0xF9) and Plain Text (0x01) extensions: kept.
  defp gif_blocks(<<0x21, label, rest::binary>>, acc) when label in [0xF9, 0x01] do
    case gif_sub_blocks(rest, []) do
      {:ok, sub_iodata, rest} -> gif_blocks(rest, [sub_iodata, <<0x21, label>> | acc])
      :error -> :error
    end
  end

  # Other unknown extensions: dropped.
  defp gif_blocks(<<0x21, _label, rest::binary>>, acc) do
    case gif_sub_blocks(rest, []) do
      {:ok, _dropped, rest} -> gif_blocks(rest, acc)
      :error -> :error
    end
  end

  defp gif_blocks(_data, _acc), do: :error

  defp gif_sub_blocks(<<0, rest::binary>>, acc), do: {:ok, Enum.reverse([<<0>> | acc]), rest}

  defp gif_sub_blocks(<<size, rest::binary>>, acc) when size > 0 and byte_size(rest) >= size do
    <<chunk::binary-size(^size), rest::binary>> = rest
    gif_sub_blocks(rest, [<<size, chunk::binary>> | acc])
  end

  defp gif_sub_blocks(_data, _acc), do: :error

  defp gif_color_table_size(packed) do
    if band(packed, 0x80) != 0, do: 3 * (1 <<< (band(packed, 0x07) + 1)), else: 0
  end
end
