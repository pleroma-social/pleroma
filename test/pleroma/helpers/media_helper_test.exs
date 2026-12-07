# Pleroma: A lightweight social networking server
# Copyright © 2017-2022 Pleroma Authors <https://pleroma.social/>
# SPDX-License-Identifier: AGPL-3.0-only

defmodule Pleroma.Helpers.MediaHelperTest do
  use ExUnit.Case, async: true

  alias Pleroma.Helpers.MediaHelper

  # a RIFF/WEBP header with a first chunk and its first payload byte
  defp webp(chunk, first_byte) do
    payload = <<first_byte, 0::size(72)>>

    "RIFF" <>
      <<byte_size(payload) + 12::little-32>> <> "WEBP" <> chunk <> <<10::little-32>> <> payload
  end

  describe "animated_webp?/1" do
    test "is true for an animated WebP" do
      assert MediaHelper.animated_webp?(File.read!("test/fixtures/animated.webp"))
    end

    test "is false for a still lossy WebP (VP8)" do
      refute MediaHelper.animated_webp?(File.read!("test/fixtures/still.webp"))
    end

    test "is false for a still lossless WebP (VP8L)" do
      refute MediaHelper.animated_webp?(webp("VP8L", 0x02))
    end

    test "is false for a VP8X WebP without the animation flag" do
      # alpha only
      refute MediaHelper.animated_webp?(webp("VP8X", 0x10))
    end

    test "is true for a VP8X WebP with the animation flag" do
      assert MediaHelper.animated_webp?(webp("VP8X", 0x02))
    end

    test "is false for other files" do
      refute MediaHelper.animated_webp?(File.read!("test/fixtures/image.gif"))
      refute MediaHelper.animated_webp?(File.read!("test/fixtures/image.png"))
    end

    test "is false for short or empty binaries" do
      refute MediaHelper.animated_webp?("")
      refute MediaHelper.animated_webp?("RIFF")
      refute MediaHelper.animated_webp?(binary_part(webp("VP8X", 0x02), 0, 20))
    end
  end

  describe "allowed_image_type?/1" do
    test "allows JPEG, PNG, GIF and WebP" do
      for type <- ~w(image/jpeg image/png image/gif image/webp) do
        assert :ok = MediaHelper.allowed_image_type?(type)
      end
    end

    # HEIC/AVIF depend on a setting: the (sync) media proxy controller tests cover them
    test "rejects other image types" do
      for type <- ~w(image/svg+xml image/bmp image/tiff image/jxl image/jp2) do
        assert {:error, :untrusted_image_type} = MediaHelper.allowed_image_type?(type), type
      end
    end
  end

  @tag skip: is_nil(System.find_executable("ffmpeg"))
  test "grabs a JPEG from raw H.264" do
    url = "https://example.com/black.h264"

    # One 16x16 black frame generated with libx264 as an Annex B stream.
    clip = Base.decode64!("AAAAAWdCwAraewEQAAADABAAAAMDKPEiagAAAAFozg/IAAABZYiEOiYoAAkC4A==")

    Mox.expect(Pleroma.CachexMock, :exists?, fn :failed_media_helper_url_cache, ^url ->
      {:ok, false}
    end)

    Tesla.Mock.mock(fn %{method: :get, url: ^url} ->
      %Tesla.Env{status: 200, body: clip}
    end)

    assert {:ok, <<0xFF, 0xD8, _::binary>>} = MediaHelper.video_framegrab(url)
  end

  test "image_resize/2 refuses a body that is not an image" do
    url = "https://example.com/not-an-image.png"

    Tesla.Mock.mock(fn %{method: :get, url: ^url} ->
      %Tesla.Env{status: 200, body: File.read!("test/fixtures/video.mp4")}
    end)

    assert {:error, :incorrect_mime_prefix} =
             MediaHelper.image_resize(url, %{max_width: 32, max_height: 32, quality: 85})
  end

  describe "image_resize/2" do
    @url "https://example.com/animated.webp"
    @options %{max_width: 32, max_height: 32, quality: 85}

    setup do
      Tesla.Mock.mock(fn %{method: :get, url: @url} ->
        %Tesla.Env{status: 200, body: File.read!("test/fixtures/animated.webp")}
      end)

      :ok
    end

    test "does not resize an animated WebP" do
      assert {:error, :animated} = MediaHelper.image_resize(@url, @options)
    end

    test "with `still: true`, resizes the first frame of an animated WebP" do
      assert {:ok, <<0xFF, 0xD8, _::binary>>} =
               MediaHelper.image_resize(@url, Map.put(@options, :still, true))
    end
  end
end
