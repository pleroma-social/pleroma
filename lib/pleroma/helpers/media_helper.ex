# Pleroma: A lightweight social networking server
# Copyright © 2017-2022 Pleroma Authors <https://pleroma.social/>
# SPDX-License-Identifier: AGPL-3.0-only

defmodule Pleroma.Helpers.MediaHelper do
  @moduledoc """
  Handles common media-related operations.
  """

  alias Pleroma.HTTP
  alias Vix.Vips.Operation

  require Logger

  @cachex Pleroma.Config.get([:cachex, :provider], Cachex)

  # TODO: Drop once Vix supportes vips_block_untrusted_set(TRUE)
  # Current as of 2026-08-14 @ master excluding libraries
  # libmatio (RoR RCE CVE-2026-66066) excluded, because it's MIME type prefix is application/
  @vips_untrusted_media_types [
    # JPEG2K
    "image/jp2",
    "image/x-jp2-codestream",
    "image/jpx",
    "image/jpm",
    "video/mj2",

    # RGBE image format
    "image/vnd.radiance",

    # Quite OK image
    "image/qoi",

    # PPM
    "image/x-portable-pixmap",

    # make formatter happy
    "image/fits",
    "image/jxl",
    "image/svg+xml",
    "image/svg+xml-compressed",
    "image/x-exr",
    "image/x-hdr"
  ]

  def missing_dependencies do
    Enum.reduce([ffmpeg: "ffmpeg"], [], fn {sym, executable}, acc ->
      if Pleroma.Utils.command_available?(executable) do
        acc
      else
        [sym | acc]
      end
    end)
  end

  # an animated WebP stays the original unless a still is asked for
  def image_resize(url, options) do
    with {:ok, env} <- HTTP.get(url, [], http_client_opts()),
         content_type <- Tesla.get_header(env, "content-type"),
         {:ok, content_type} <- ensure_content_type_matches(env.body, url, content_type),
         [prefix | _] <- String.split(content_type, "/", trim: true),
         true <- prefix == "image",
         :ok <- allowed_image_type?(content_type),
         {:animated, false} <- {:animated, !options[:still] and animated_webp?(env.body)},
         {:ok, resized} <-
           Operation.thumbnail_buffer(env.body, options.max_width,
             height: options.max_height,
             size: :VIPS_SIZE_DOWN
           ) do
      case options[:format] do
        "png" -> Operation.pngsave_buffer(resized, Q: options[:quality])
        "avif" -> avif_save(resized, options)
        _ -> Operation.jpegsave_buffer(resized, Q: options[:quality], interlace: true)
      end
    else
      {:animated, true} ->
        {:error, :animated}

      {:error, _} = error ->
        error

      false ->
        Logger.warning(
          "#{__MODULE__} non-image MIME type file passed to image processing, possible spoofing. URL: #{url}"
        )

        false
    end
  end

  @doc """
  Whether a binary is an animated WebP: a VP8X first chunk with the
  animation flag.
  """
  @spec animated_webp?(binary()) :: boolean()
  def animated_webp?(
        <<"RIFF", _::binary-size(4), "WEBP", "VP8X", _::binary-size(4), flags, _::binary>>
      ),
      do: Bitwise.band(flags, 0x02) != 0

  def animated_webp?(_binary), do: false

  @doc """
  Whether this libvips can encode AVIF. Vix makes its operations from the
  libvips it is compiled against; the bundled one has no HEIF encoder, a
  platform libvips with libheif and an AV1 encoder (libaom) has.
  """
  @spec avif_supported?() :: boolean()
  def avif_supported? do
    Code.ensure_loaded?(Operation) and function_exported?(Operation, :heifsave_buffer, 2)
  end

  # called through apply/3: without libheif the function does not exist
  defp avif_save(image, options) do
    # credo:disable-for-next-line Credo.Check.Refactor.Apply
    apply(Operation, :heifsave_buffer, [
      image,
      [
        Q: options[:quality],
        effort: options[:effort],
        compression: :VIPS_FOREIGN_HEIF_COMPRESSION_AV1
      ]
    ])
  end

  # Keep playlist demuxers out of the stdin-only frame grab.
  @framegrab_formats "mov,mp4,m4a,3gp,3g2,mj2,matroska,webm,avi,asf,flv,mpegts,ogg,mpeg,h264,hevc"

  @doc false
  def framegrab_argv(executable) do
    [
      executable,
      "-protocol_whitelist",
      "pipe",
      "-format_whitelist",
      @framegrab_formats,
      "-i",
      "pipe:0",
      "-vframes",
      "1",
      "-f",
      "mjpeg",
      "pipe:1"
    ]
  end

  # Note: video thumbnail is intentionally not resized (always has original dimensions)
  @spec video_framegrab(String.t()) :: {:ok, binary()} | {:error, any()}
  def video_framegrab(url) do
    with executable when is_binary(executable) <- System.find_executable("ffmpeg"),
         {:ok, false} <- @cachex.exists?(:failed_media_helper_cache, url),
         {:ok, env} <- HTTP.get(url, [], http_client_opts()),
         content_type <- Tesla.get_header(env, "content-type"),
         {:ok, content_type} <- ensure_content_type_matches(env.body, url, content_type),
         [prefix | _] <- String.split(content_type, "/", trim: true),
         true <- prefix == "video",
         {:ok, pid} <- StringIO.open(env.body) do
      body_stream = IO.binstream(pid, 1)

      task =
        Task.async(fn ->
          Exile.stream!(
            framegrab_argv(executable),
            input: body_stream,
            ignore_epipe: true,
            stderr: :disable
          )
          |> Enum.into(<<>>)
        end)

      case Task.yield(task, 5_000) do
        {:ok, result} ->
          {:ok, result}

        _ ->
          Task.shutdown(task)
          @cachex.put(:failed_media_helper_cache, url, nil)
          {:error, {:ffmpeg, :timeout}}
      end
    else
      nil ->
        {:error, {:ffmpeg, :command_not_found}}

      {:error, _} = error ->
        error

      false ->
        Logger.warning(
          "#{__MODULE__} non-video MIME type file passed to video processing, possible spoofing. URL: #{url}"
        )

        false
    end
  end

  defp http_client_opts, do: Pleroma.Config.get([:media_proxy, :proxy_opts, :http], pool: :media)

  @spec ensure_content_type_matches(binary(), binary()) ::
          {:ok, binary()} | {:error, :mismatched_content_type} | {:error, :content_type_missing}
  def ensure_content_type_matches(body, received_content_type)

  def ensure_content_type_matches(_, nil), do: {:error, :content_type_missing}

  def ensure_content_type_matches(body, received_content_type),
    do: ensure_content_type_matches(body, nil, received_content_type)

  @spec ensure_content_type_matches(binary(), binary() | nil, binary()) ::
          {:ok, binary()} | {:error, :mismatched_content_type} | {:error, :content_type_missing}
  def ensure_content_type_matches(body, url, received_content_type)

  def ensure_content_type_matches(_, _, nil), do: {:error, :content_type_missing}

  def ensure_content_type_matches(body, url, received_content_type) do
    with {:ok, %Majic.Result{mime_type: content_type}} <-
           Majic.perform({:bytes, body}, pool: Pleroma.MajicPool) do
      cond do
        content_type == received_content_type ->
          {:ok, content_type}

        true ->
          if url do
            Logger.warning(
              "#{__MODULE__} mismatched content types from server, possible spoofing. URL: #{url}"
            )
          else
            Logger.warning(
              "#{__MODULE__} mismatched content types from server, possible spoofing."
            )
          end

          {:error, :mismatched_content_type}
      end
    end
  end

  # TODO: Drop once Vix supportes vips_block_untrusted_set(TRUE)
  def allowed_image_type?(content_type) do
    bypass = Pleroma.Config.get([__MODULE__, :bypass_image_type_blacklist], false)

    case bypass do
      true ->
        :ok

      _ ->
        if content_type not in @vips_untrusted_media_types,
          do: :ok,
          else: {:error, :blacklisted_image_type}
    end
  end
end
