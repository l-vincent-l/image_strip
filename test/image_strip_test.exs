defmodule ImageStripTest do
  use ExUnit.Case, async: true

  doctest ImageStrip

  # Written into the fixtures by exiftool: a GPS position, a camera, an
  # author (XMP), a city (IPTC), a comment.
  @secrets ["SecretCam", "Jane Doe", "Paris", "taken at home"]

  defp fixture(name), do: File.read!(Path.expand("fixtures/#{name}", __DIR__))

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
    test "auto-detects and strips supported formats" do
      for {file, expected_secrets} <- [
            {"photo.jpg", @secrets},
            {"photo.png", ["SecretCam", "Jane Doe", "taken at home"]},
            {"photo.webp", ["SecretCam", "Jane Doe"]}
          ] do
        data = fixture(file)
        assert {:ok, stripped} = ImageStrip.strip(data)
        for secret <- expected_secrets, do: refute(stripped =~ secret)
      end

      gif = fixture("plain.gif")
      assert ImageStrip.strip(gif) == {:ok, gif}
    end

    test "refuses unsupported content" do
      assert ImageStrip.strip("<svg/>") == {:error, :unsupported_type}
      assert ImageStrip.strip("") == {:error, :unsupported_type}

      assert ImageStrip.strip(fixture("plain.png"), "image/svg+xml") ==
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

    test "writes no EXIF when the orientation is the default one" do
      tiff = <<"II", 42::little-16, 8::little-32, 0::little-16, 0::32>>
      exif = <<"Exif", 0, 0, tiff::binary>>

      jpeg =
        <<0xFF, 0xD8, 0xFF, 0xE1, byte_size(exif) + 2::16, exif::binary, 0xFF, 0xDA, 0, 2, "scan",
          0xFF, 0xD9>>

      assert ImageStrip.strip(jpeg, "image/jpeg") ==
               {:ok, <<0xFF, 0xD8, 0xFF, 0xDA, 0, 2, "scan", 0xFF, 0xD9>>}
    end

    test "refuses a broken structure rather than keep the metadata" do
      assert ImageStrip.strip(<<0xFF, 0xD8, 0xFF, 0xE1, 0xFF, 0xFF, "short">>, "image/jpeg") ==
               {:error, :unsupported_type}

      assert ImageStrip.strip(<<0xFF, 0xD8, "no marker">>, "image/jpeg") ==
               {:error, :unsupported_type}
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

    test "drops what follows IEND" do
      plain = fixture("plain.png")
      assert ImageStrip.strip(plain <> "hidden", "image/png") == {:ok, plain}
    end

    test "refuses a truncated chunk" do
      plain = fixture("plain.png")
      truncated = binary_part(plain, 0, byte_size(plain) - 20)
      assert ImageStrip.strip(truncated, "image/png") == {:error, :unsupported_type}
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

    test "drops trailing bytes and refuses truncated WebP" do
      photo = fixture("photo.webp")
      assert {:ok, stripped} = ImageStrip.strip(photo <> "hidden-after-riff", "image/webp")
      refute stripped =~ "hidden-after-riff"

      truncated = binary_part(photo, 0, byte_size(photo) - 10)
      assert ImageStrip.strip(truncated, "image/webp") == {:error, :unsupported_type}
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

    test "refuses a truncated GIF" do
      plain = fixture("plain.gif")
      truncated = binary_part(plain, 0, byte_size(plain) - 2)
      assert ImageStrip.strip(truncated, "image/gif") == {:error, :unsupported_type}
    end
  end
end
