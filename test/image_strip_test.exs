defmodule ImageStripTest do
  use ExUnit.Case, async: true

  doctest ImageStrip

  # Written into the fixtures by exiftool: a GPS position, a camera, an
  # author (XMP), a city (IPTC), a comment.
  @secrets ["SecretCam", "Jane Doe", "Paris", "taken at home"]

  defp fixture(name), do: File.read!(Path.expand("fixtures/#{name}", __DIR__))

  defp jpeg_segment(marker, payload),
    do: <<0xFF, marker, byte_size(payload) + 2::16, payload::binary>>

  defp png_chunk(type, data) do
    crc = :erlang.crc32([type, data])
    <<byte_size(data)::32, type::binary-4, data::binary, crc::32>>
  end

  defp webp_chunk(fourcc, data) do
    pad = if rem(byte_size(data), 2) == 1, do: <<0>>, else: <<>>
    <<fourcc::binary-4, byte_size(data)::little-32, data::binary, pad::binary>>
  end

  defp webp_container(chunks) do
    body = IO.iodata_to_binary(chunks)
    <<"RIFF", byte_size(body) + 4::little-32, "WEBP", body::binary>>
  end

  defp exif_with_orientation(orientation, endian, extra_tag?) do
    entries =
      case {endian, extra_tag?} do
        {:big, false} ->
          <<1::big-16, 0x0112::big-16, 3::big-16, 1::big-32, orientation::big-16, 0::16>>

        {:big, true} ->
          <<2::big-16, 0x010F::big-16, 2::big-16, 4::big-32, "Cam", 0, 0x0112::big-16, 3::big-16,
            1::big-32, orientation::big-16, 0::16>>

        {:little, false} ->
          <<1::little-16, 0x0112::little-16, 3::little-16, 1::little-32, orientation::little-16,
            0::16>>

        {:little, true} ->
          <<2::little-16, 0x010F::little-16, 2::little-16, 4::little-32, "Cam", 0,
            0x0112::little-16, 3::little-16, 1::little-32, orientation::little-16, 0::16>>
      end

    tiff_header =
      case endian do
        :big -> <<"MM", 42::big-16, 8::big-32>>
        :little -> <<"II", 42::little-16, 8::little-32>>
      end

    <<"Exif", 0, 0, tiff_header::binary, entries::binary, 0::32>>
  end

  describe "detect/1" do
    test "recognizes JPEG, PNG, WebP, and GIF magic bytes" do
      assert ImageStrip.detect(fixture("photo.jpg")) == {:ok, "image/jpeg"}
      assert ImageStrip.detect(fixture("photo.png")) == {:ok, "image/png"}
      assert ImageStrip.detect(fixture("photo.webp")) == {:ok, "image/webp"}
      assert ImageStrip.detect(fixture("plain.gif")) == {:ok, "image/gif"}
      assert ImageStrip.detect("GIF87a" <> <<0, 0>>) == {:ok, "image/gif"}
    end

    test "refuses SVG, empty, non-image, and non-binary inputs" do
      for input <- ["<svg xmlns=\"http://www.w3.org/2000/svg\"/>", "plain text", "", nil] do
        assert ImageStrip.detect(input) == {:error, :unsupported_type}
      end
    end
  end

  describe "strip/1" do
    test "auto-detects, strips supported formats, and is idempotent" do
      for {file, expected_secrets} <- [
            {"photo.jpg", @secrets},
            {"photo.png", ["SecretCam", "Jane Doe", "taken at home"]},
            {"photo.webp", ["SecretCam", "Jane Doe"]},
            {"plain.gif", []},
            {"plain.png", []}
          ] do
        data = fixture(file)
        assert {:ok, stripped} = ImageStrip.strip(data)
        for secret <- expected_secrets, do: refute(stripped =~ secret)
        assert ImageStrip.strip(stripped) == {:ok, stripped}
      end
    end

    test "refuses unsupported content and mismatched content types" do
      assert ImageStrip.strip("<svg/>") == {:error, :unsupported_type}
      assert ImageStrip.strip("") == {:error, :unsupported_type}

      assert ImageStrip.strip(fixture("plain.png"), "image/svg+xml") ==
               {:error, :unsupported_type}

      assert ImageStrip.strip(fixture("plain.png"), "image/jpeg") ==
               {:error, :unsupported_type}
    end
  end

  describe "JPEG" do
    setup do
      %{photo: fixture("photo.jpg")}
    end

    test "drops EXIF, XMP, IPTC and comments", %{photo: photo} do
      for secret <- @secrets, do: assert(photo =~ secret)

      assert {:ok, stripped} = ImageStrip.strip(photo, "image/jpeg")
      for secret <- @secrets, do: refute(stripped =~ secret)
      # no GPS IFD (tag 0x8825) left
      refute stripped =~ <<0x88, 0x25>>
      refute stripped =~ <<0x25, 0x88>>
    end

    test "keeps the image and its orientation", %{photo: photo} do
      assert {:ok, stripped} = ImageStrip.strip(photo, "image/jpeg")
      assert <<0xFF, 0xD8, _::binary>> = stripped
      assert String.ends_with?(stripped, <<0xFF, 0xD9>>)
      # the scan, from its SOS marker on, is unchanged
      [_, scan] = :binary.split(photo, <<0xFF, 0xDA>>)
      assert String.ends_with?(stripped, scan)

      assert stripped =~
               <<"Exif", 0, 0, "MM", 42::16, 8::32, 1::16, 0x0112::16, 3::16, 1::32, 6::16>>
    end

    test "handles all orientations 1..8 in both big-endian and little-endian TIFF" do
      scan = <<0xFF, 0xDA, 0, 2, "scan", 0xFF, 0xD9>>

      for endian <- [:big, :little], extra_tag? <- [false, true], orientation <- 1..8 do
        exif = exif_with_orientation(orientation, endian, extra_tag?)
        jpeg = <<0xFF, 0xD8>> <> jpeg_segment(0xE1, exif) <> scan

        assert {:ok, stripped} = ImageStrip.strip(jpeg, "image/jpeg")

        if orientation == 1 do
          assert stripped == <<0xFF, 0xD8>> <> scan
        else
          assert stripped =~
                   <<"Exif", 0, 0, "MM", 42::16, 8::32, 1::16, 0x0112::16, 3::16, 1::32,
                     orientation::16>>

          refute stripped =~ "Cam"
        end
      end
    end

    test "drops malformed or out-of-bounds EXIF TIFF headers safely" do
      scan = <<0xFF, 0xDA, 0, 2, "scan", 0xFF, 0xD9>>

      bad_exifs = [
        <<"Exif", 0, 0, "XX", 42::16, 8::32>>,
        <<"Exif", 0, 0, "MM", 42::16, 9999::32>>,
        <<"Exif", 0, 0, "II", 42::little-16, 8::little-32, 65_535::little-16, 0::32>>
      ]

      for exif <- bad_exifs do
        jpeg = <<0xFF, 0xD8>> <> jpeg_segment(0xE1, exif) <> scan
        assert ImageStrip.strip(jpeg, "image/jpeg") == {:ok, <<0xFF, 0xD8>> <> scan}
      end
    end

    test "keeps orientation when XMP APP1 precedes EXIF APP1 and ignores duplicate EXIF" do
      scan = <<0xFF, 0xDA, 0, 2, "scan", 0xFF, 0xD9>>
      xmp = jpeg_segment(0xE1, <<"http://ns.adobe.com/xap/1.0/", 0, "<xmp>Jane</xmp>">>)
      exif1 = jpeg_segment(0xE1, exif_with_orientation(8, :little, true))
      exif2 = jpeg_segment(0xE1, exif_with_orientation(3, :big, false))

      jpeg = <<0xFF, 0xD8>> <> xmp <> exif1 <> exif2 <> scan
      assert {:ok, stripped} = ImageStrip.strip(jpeg, "image/jpeg")

      refute stripped =~ "Jane"
      refute stripped =~ "Cam"

      assert stripped =~
               <<"Exif", 0, 0, "MM", 42::16, 8::32, 1::16, 0x0112::16, 3::16, 1::32, 8::16>>

      assert length(:binary.matches(stripped, "Exif")) == 1
    end

    test "allowlists JFIF (without thumbnail), ICC_PROFILE, and Adobe APP14 while dropping other APPn" do
      scan = <<0xFF, 0xDA, 0, 2, "scan", 0xFF, 0xD9>>
      # JFIF with a 2x1 RGB thumbnail (6 bytes) that must be stripped
      jfif_with_thumb =
        jpeg_segment(0xE0, <<"JFIF", 0, 1, 2, 1, 72::16, 72::16, 2, 1, "RGBRGB">>)

      expected_jfif = jpeg_segment(0xE0, <<"JFIF", 0, 1, 2, 1, 72::16, 72::16, 0, 0>>)
      jfxx = jpeg_segment(0xE0, <<"JFXX", 0, 0x10, "thumb">>)
      canon_ciff = jpeg_segment(0xE0, <<"II", 0x1A, 0, 0, 0, "HEAPJPGM", "secret">>)
      icc = jpeg_segment(0xE2, <<"ICC_PROFILE", 0, 1, 1, "profile-data">>)
      mpf = jpeg_segment(0xE2, <<"MPF", 0, "multi-picture-meta">>)
      kodak_meta = jpeg_segment(0xE3, <<"Meta", 0, 0, "CameraOwner">>)
      c2pa = jpeg_segment(0xEB, <<"JP", 0, 0, "jumb-c2pa">>)
      ducky = jpeg_segment(0xEC, <<"Ducky", 0, "OlympusSerial">>)
      adobe = jpeg_segment(0xEE, <<"Adobe", 0, 100::16, 0::16, 0::16, 1>>)

      jpeg =
        IO.iodata_to_binary([
          <<0xFF, 0xD8>>,
          jfif_with_thumb,
          jfxx,
          canon_ciff,
          icc,
          mpf,
          kodak_meta,
          c2pa,
          ducky,
          adobe,
          scan
        ])

      assert {:ok, stripped} = ImageStrip.strip(jpeg, "image/jpeg")

      assert stripped == IO.iodata_to_binary([<<0xFF, 0xD8>>, expected_jfif, icc, adobe, scan])
    end

    test "preserves restart markers and stuffed 0xFF00 bytes inside entropy scans" do
      jpeg =
        <<0xFF, 0xD8, 0xFF, 0xDA, 0, 2, "a", 0xFF, 0x00, "b", 0xFF, 0xD0, "c", 0xFF, 0xD7, "d",
          0xFF, 0xD9>>

      assert ImageStrip.strip(jpeg, "image/jpeg") == {:ok, jpeg}
    end

    test "refuses broken, truncated, or invalid-length structures" do
      for bad <- [
            <<0xFF, 0xD8, 0xFF, 0xE1, 0xFF, 0xFF, "short">>,
            <<0xFF, 0xD8, 0xFF, 0xE1, 0, 1, "bad-len">>,
            <<0xFF, 0xD8, 0xFF, 0xE1, 0, 0>>,
            <<0xFF, 0xD8, "no marker">>,
            <<0xFF, 0xD8, 0xFF, 0xDA, 0, 2, "scan-without-eoi">>,
            <<0xFF, 0xD8, 0xFF, 0xFF, 0xFF>>
          ] do
        assert ImageStrip.strip(bad, "image/jpeg") == {:error, :unsupported_type}
      end
    end

    test "drops trailing bytes after EOI and inter-scan metadata", %{photo: photo} do
      assert {:ok, stripped} = ImageStrip.strip(photo <> "hidden-after-eoi", "image/jpeg")
      refute stripped =~ "hidden-after-eoi"
      assert String.ends_with?(stripped, <<0xFF, 0xD9>>)

      comment = "secret-between-scans"

      progressive =
        <<0xFF, 0xD8, 0xFF, 0xDA, 0, 2, "scan1", 0xFF, 0x00, "more", 0xFF, 0xFE,
          byte_size(comment) + 2::16, comment::binary, 0xFF, 0xDA, 0, 2, "scan2", 0xFF, 0xD9,
          "trailing">>

      assert {:ok, stripped} = ImageStrip.strip(progressive, "image/jpeg")
      refute stripped =~ comment
      refute stripped =~ "trailing"

      assert stripped ==
               <<0xFF, 0xD8, 0xFF, 0xDA, 0, 2, "scan1", 0xFF, 0x00, "more", 0xFF, 0xDA, 0, 2,
                 "scan2", 0xFF, 0xD9>>
    end

    test "skips long 0xFF fill-byte runs in linear time" do
      fill = :binary.copy(<<0xFF>>, 80_000)
      jpeg = <<0xFF, 0xD8, fill::binary, 0xDA, 0, 2, "scan", fill::binary, 0xD9>>

      assert {:ok, stripped} = ImageStrip.strip(jpeg, "image/jpeg")
      assert stripped == <<0xFF, 0xD8, 0xFF, 0xDA, 0, 2, "scan", 0xFF, 0xD9>>
    end
  end

  describe "PNG" do
    test "drops eXIf and the text chunks, keeps the image" do
      photo = fixture("photo.png")
      for secret <- ["SecretCam", "Jane Doe", "taken at home"], do: assert(photo =~ secret)

      assert {:ok, stripped} = ImageStrip.strip(photo, "image/png")
      for secret <- @secrets, do: refute(stripped =~ secret)
      refute stripped =~ "eXIf"
      refute stripped =~ "iTXt"
      assert stripped =~ "IDAT"
      assert String.ends_with?(stripped, <<"IEND", 0xAE, 0x42, 0x60, 0x82>>)
    end

    test "drops eXIf, tEXt, zTXt, iTXt, tIME, and dSIG while keeping color and animation chunks" do
      sig = <<0x89, "PNG", 0x0D, 0x0A, 0x1A, 0x0A>>
      ihdr = png_chunk("IHDR", <<1::32, 1::32, 8, 2, 0, 0, 0>>)
      iccp = png_chunk("iCCP", <<"sRGB", 0, 0, "icc">>)
      srgb = png_chunk("sRGB", <<0>>)
      actl = png_chunk("acTL", <<2::32, 0::32>>)
      idat1 = png_chunk("IDAT", "part1")
      idat2 = png_chunk("IDAT", "part2")
      iend = png_chunk("IEND", <<>>)

      dirty =
        IO.iodata_to_binary([
          sig,
          ihdr,
          iccp,
          srgb,
          actl,
          png_chunk("eXIf", "exif-bytes"),
          png_chunk("tEXt", <<"Author", 0, "Alice">>),
          png_chunk("zTXt", <<"Comment", 0, 0, "zipped">>),
          png_chunk("iTXt", <<"Title", 0, 0, 0, 0, 0, "Secret">>),
          png_chunk("tIME", <<2026::16, 12, 16, 10, 0, 0>>),
          idat1,
          png_chunk("dSIG", "signature-cert"),
          idat2,
          iend,
          "trailing"
        ])

      assert {:ok, stripped} = ImageStrip.strip(dirty, "image/png")
      assert stripped == IO.iodata_to_binary([sig, ihdr, iccp, srgb, actl, idat1, idat2, iend])
    end

    test "drops what follows IEND" do
      plain = fixture("plain.png")
      assert ImageStrip.strip(plain <> "hidden", "image/png") == {:ok, plain}
    end

    test "refuses truncated chunks and PNGs missing IEND" do
      plain = fixture("plain.png")
      truncated = binary_part(plain, 0, byte_size(plain) - 20)
      assert ImageStrip.strip(truncated, "image/png") == {:error, :unsupported_type}

      sig = <<0x89, "PNG", 0x0D, 0x0A, 0x1A, 0x0A>>
      no_iend = sig <> png_chunk("IHDR", <<1::32, 1::32, 8, 2, 0, 0, 0>>)
      assert ImageStrip.strip(no_iend, "image/png") == {:error, :unsupported_type}
    end
  end

  describe "WebP" do
    test "drops EXIF and XMP, and their flags" do
      photo = fixture("photo.webp")
      assert {:ok, stripped} = ImageStrip.strip(photo, "image/webp")

      for secret <- ["SecretCam", "Jane Doe"], do: refute(stripped =~ secret)
      refute stripped =~ "EXIF"
      refute stripped =~ "XMP "

      assert <<"RIFF", size::little-32, "WEBP", body::binary>> = stripped
      assert size == byte_size(body) + 4

      # a VP8X left keeps no metadata flag
      case :binary.match(stripped, "VP8X") do
        {at, _} ->
          <<_::binary-size(^at + 8), flags, _::binary>> = stripped
          assert Bitwise.band(flags, 0x0C) == 0

        :nomatch ->
          :ok
      end
    end

    test "drops non-standard XMP\\0 chunks, handles odd-length RIFF padding, and preserves other VP8X flags" do
      # VP8X flags: ICCP (0x20) | Alpha (0x10) | EXIF (0x08) | XMP (0x04) | Anim (0x02) = 0x3E
      vp8x_dirty = webp_chunk("VP8X", <<0x3E, 0, 0, 0, 10::little-24, 10::little-24>>)
      vp8x_clean = webp_chunk("VP8X", <<0x32, 0, 0, 0, 10::little-24, 10::little-24>>)
      # Odd-length kept chunk (5 bytes) and odd-length dropped chunks (5 and 7 bytes)
      iccp = webp_chunk("ICCP", "12345")
      vp8 = webp_chunk("VP8 ", "pixeldata")
      exif = webp_chunk("EXIF", "12345")
      xmp_nul = webp_chunk(<<"XMP", 0>>, "email@a")

      dirty = webp_container([vp8x_dirty, iccp, vp8, exif, xmp_nul])
      assert {:ok, stripped} = ImageStrip.strip(dirty, "image/webp")
      assert stripped == webp_container([vp8x_clean, iccp, vp8])
    end

    test "keeps simple WebP without VP8X unchanged" do
      simple = webp_container([webp_chunk("VP8L", "lossless")])
      assert ImageStrip.strip(simple, "image/webp") == {:ok, simple}
    end

    test "drops trailing bytes and refuses invalid or truncated WebP" do
      photo = fixture("photo.webp")
      assert {:ok, stripped} = ImageStrip.strip(photo <> "hidden-after-riff", "image/webp")
      refute stripped =~ "hidden-after-riff"

      truncated = binary_part(photo, 0, byte_size(photo) - 10)
      assert ImageStrip.strip(truncated, "image/webp") == {:error, :unsupported_type}

      assert ImageStrip.strip(<<"RIFF", 2::little-32, "WEBP">>, "image/webp") ==
               {:error, :unsupported_type}
    end
  end

  describe "GIF" do
    test "keeps a plain GIF as is" do
      gif = fixture("plain.gif")
      assert ImageStrip.strip(gif, "image/gif") == {:ok, gif}
    end

    test "drops comment extensions, XMP extensions and trailing bytes, keeping NETSCAPE2.0" do
      plain = fixture("plain.gif")
      prefix = binary_part(plain, 0, byte_size(plain) - 1)
      comment = <<0x21, 0xFE, 6, "secret", 0>>
      xmp = <<0x21, 0xFF, 11, "XMP DataXMP", 4, "meta", 0>>
      netscape = <<0x21, 0xFF, 11, "NETSCAPE2.0", 3, 1, 0, 0, 0>>

      dirty = prefix <> comment <> xmp <> netscape <> <<0x3B, "hidden">>
      assert {:ok, stripped} = ImageStrip.strip(dirty, "image/gif")

      refute stripped =~ "secret"
      refute stripped =~ "XMP DataXMP"
      refute stripped =~ "hidden"
      assert stripped =~ "NETSCAPE2.0"
      assert stripped == prefix <> netscape <> <<0x3B>>
    end

    test "handles GIF87a, animated frames with local color tables, ANIMEXTS1.0, and unknown extensions" do
      # Minimal GIF87a with 2-color GCT (packed 0x80 -> 6 bytes)
      gct = <<0, 0, 0, 255, 255, 255>>
      lsd = <<1::little-16, 1::little-16, 0x80, 0, 0>>
      # Frame 1 with 2-color LCT (packed 0x80 -> 6 bytes)
      lct = <<255, 0, 0, 0, 255, 0>>
      gce = <<0x21, 0xF9, 4, 0, 10::little-16, 0, 0>>
      animexts = <<0x21, 0xFF, 11, "ANIMEXTS1.0", 3, 1, 0, 0, 0>>
      plain_text = <<0x21, 0x01, 12, 0::96, 2, "hi", 0>>
      frame = <<0x2C, 0::16, 0::16, 1::little-16, 1::little-16, 0x80>> <> lct <> <<2, 2, 0, 1, 0>>

      multi_comment = <<0x21, 0xFE, 4, "part", 5, "two!!", 0>>
      unknown_ext = <<0x21, 0xAA, 3, "foo", 0>>

      dirty =
        IO.iodata_to_binary([
          "GIF87a",
          lsd,
          gct,
          animexts,
          multi_comment,
          unknown_ext,
          gce,
          plain_text,
          frame,
          <<0x3B, "after-trailer">>
        ])

      assert {:ok, stripped} = ImageStrip.strip(dirty)

      assert stripped ==
               IO.iodata_to_binary([
                 "GIF87a",
                 lsd,
                 gct,
                 animexts,
                 gce,
                 plain_text,
                 frame,
                 <<0x3B>>
               ])
    end

    test "refuses truncated GIFs (GCT, LCT, sub-blocks, or missing trailer)" do
      plain = fixture("plain.gif")
      truncated = binary_part(plain, 0, byte_size(plain) - 2)
      assert ImageStrip.strip(truncated, "image/gif") == {:error, :unsupported_type}

      # GCT declared as 6 bytes (packed 0x80) but only 2 bytes present
      bad_gct = <<"GIF89a", 1::little-16, 1::little-16, 0x80, 0, 0, 0, 0>>
      assert ImageStrip.strip(bad_gct, "image/gif") == {:error, :unsupported_type}

      # LCT declared as 6 bytes (packed 0x80) but truncated
      bad_lct =
        <<"GIF89a", 1::little-16, 1::little-16, 0, 0, 0, 0x2C, 0::64, 0x80, 1, 2>>

      assert ImageStrip.strip(bad_lct, "image/gif") == {:error, :unsupported_type}

      # Sub-block claiming 10 bytes with only 2 present
      bad_sub = <<"GIF89a", 1::little-16, 1::little-16, 0, 0, 0, 0x21, 0xFE, 10, "ab">>
      assert ImageStrip.strip(bad_sub, "image/gif") == {:error, :unsupported_type}
    end
  end
end
