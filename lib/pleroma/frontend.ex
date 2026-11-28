# Pleroma: A lightweight social networking server
# Copyright © 2017-2022 Pleroma Authors <https://pleroma.social/>
# SPDX-License-Identifier: AGPL-3.0-only

defmodule Pleroma.Frontend do
  alias Pleroma.Config

  require Logger

  @destination_rule "is not <name>/<ref> inside the frontends directory (no '..', no extra '/', no symlink out)"

  def install(name, opts \\ []) do
    frontend_info = %{
      "ref" => opts[:ref],
      "build_url" => opts[:build_url],
      "build_dir" => opts[:build_dir]
    }

    frontend_info =
      [:frontends, :available, name]
      |> Config.get(%{})
      |> Map.merge(frontend_info, fn _key, config, cmd ->
        # This only overrides things that are actually set
        cmd || config
      end)

    ref = frontend_info["ref"]

    unless ref do
      raise "No ref given or configured"
    end

    dest = Path.join([dir(), name, ref])

    label = "#{name} (#{ref})"
    tmp_dir = Path.join(dir(), "tmp")

    with {_, :ok} <- {:path_safe, sanitize_destination(dest)},
         {_, {:ok, _}} <- {:build_dir_safe, safe_build_dir(frontend_info, tmp_dir)},
         {_, :ok} <-
           {:download_or_unzip, download_or_unzip(frontend_info, tmp_dir, opts[:file])},
         Logger.info("Installing #{label} to #{dest}"),
         :ok <- install_frontend(frontend_info, tmp_dir, dest) do
      File.rm_rf!(tmp_dir)
      Logger.info("Frontend #{label} installed to #{dest}")
    else
      {:path_safe, _} ->
        Logger.error("Frontend destination #{dest} #{@destination_rule}")
        {:error, "Destination #{dest} #{@destination_rule}"}

      {:build_dir_safe, _} ->
        build_dir = frontend_info["build_dir"]
        Logger.error("Frontend build directory #{build_dir} is outside the downloaded build")
        {:error, "Build directory #{build_dir} is outside the downloaded build"}

      {:download_or_unzip, _} ->
        Logger.info("Could not download or unzip the frontend")
        {:error, "Could not download or unzip the frontend"}
    end
  end

  def dir(opts \\ []) do
    if is_nil(opts[:static_dir]) do
      Pleroma.Config.get!([:instance, :static_dir])
    else
      opts[:static_dir]
    end
    |> Path.join("frontends")
  end

  defp download_or_unzip(frontend_info, temp_dir, nil),
    do: download_build(frontend_info, temp_dir)

  defp download_or_unzip(_frontend_info, temp_dir, file) do
    with {:ok, zip} <- File.read(Path.expand(file)) do
      unzip(zip, temp_dir)
    end
  end

  def unzip(zip, dest) do
    File.rm_rf!(dest)
    Pleroma.Backports.mkdir_p!(dest)

    case Pleroma.SafeZip.unzip_data(zip, dest, nil, max_uncompressed_size: max_unzip_size()) do
      {:ok, _} -> :ok
      error -> error
    end
  end

  @default_max_unzip_size 512 * 1024 * 1024

  defp max_unzip_size do
    case Config.get([:frontends, :max_uncompressed_size], @default_max_unzip_size) do
      size when is_integer(size) and size >= 0 ->
        size

      _ ->
        Logger.warning("Invalid :frontends, :max_uncompressed_size. Using the 512 MB default.")
        @default_max_unzip_size
    end
  end

  defp download_build(frontend_info, dest) do
    url = String.replace(frontend_info["build_url"], "${ref}", frontend_info["ref"])
    Logger.info("Downloading pre-built bundle for #{frontend_info["name"]} from #{url}")

    with {:ok, %{status: 200, body: zip_body}} <-
           Pleroma.HTTP.get(url, [], pool: :media, recv_timeout: 120_000, allow_private: true) do
      unzip(zip_body, dest)
    else
      {:error, e} -> {:error, e}
      e -> {:error, e}
    end
  end

  defp build_dir(frontend_info), do: frontend_info["build_dir"] || "dist"

  defp safe_build_dir(frontend_info, source),
    do: Path.safe_relative(build_dir(frontend_info), source)

  defp install_frontend(frontend_info, source, dest) do
    from = build_dir(frontend_info)
    File.rm_rf!(dest)
    Pleroma.Backports.mkdir_p!(dest)
    File.cp_r!(Path.join([source, from]), dest)
    :ok
  end

  # Enforces that a relative path from <static_dir>/frontends contains two directories
  # NOTE: String.split/3 `trim: true` option uneeded, Path.relative_to/3 already
  # trims trailing slashes
  # Example:
  #   Passes: <static_dir>/frontends/pleroma/develop
  #   Fails:  <static_dir>/frontends/pleroma
  #   Fails:  <static_dir>/frontends
  defp sanitize_destination(dest) do
    with {_, {:ok, relative}} <-
           {:safe_relative, dest |> Path.relative_to(dir()) |> Path.safe_relative(dir())},
         split <- Path.split(relative),
         {_, 2} <- {:split_size, length(split)} do
      :ok
    else
      {res, _} ->
        {:error, res}
    end
  end
end
