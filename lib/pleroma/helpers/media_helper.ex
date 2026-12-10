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
         {:ok, %{mime_type: content_type}} <-
           Majic.perform({:bytes, env.body}, pool: Pleroma.MajicPool),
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

        {:error, :incorrect_mime_prefix}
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
         {:ok, false} <- @cachex.exists?(:failed_media_helper_url_cache, url),
         {:ok, env} <- HTTP.get(url, [], http_client_opts()),
         {:ok, %{mime_type: content_type}} <-
           Majic.perform({:bytes, env.body}, pool: Pleroma.MajicPool),
         true <- video_type?(content_type),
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
          @cachex.put(:failed_media_helper_url_cache, url, nil)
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

        {:error, :incorrect_mime_prefix}
    end
  end

  # libmagic has no type for raw H.264/HEVC or MPEG-TS; -format_whitelist
  # limits what ffmpeg demuxes
  defp video_type?("video/" <> _), do: true
  defp video_type?("application/octet-stream"), do: true
  defp video_type?(_), do: false

  defp http_client_opts, do: Pleroma.Config.get([:media_proxy, :proxy_opts, :http], pool: :media)

  # libvips picks its loader from the bytes: only these reach it
  @image_types ~w(image/jpeg image/png image/gif image/webp)
  # libvips 8.18.6 marks heifload untrusted below libheif 1.23.2
  @heif_types ~w(image/heic image/heic-sequence image/heif image/heif-sequence image/avif)

  @doc "Whether libvips may decode an image of this (sniffed) MIME type."
  @spec allowed_image_type?(binary()) :: :ok | {:error, :untrusted_image_type}
  def allowed_image_type?(content_type) do
    if content_type in @image_types or
         (content_type in @heif_types and Pleroma.Config.get([__MODULE__, :heif_decoding], false)) do
      :ok
    else
      {:error, :untrusted_image_type}
    end
  end
end
