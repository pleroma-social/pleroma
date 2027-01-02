# Akkoma: Magically expressive social media
# Copyright © 2024 Akkoma Authors <https://akkoma.dev/>
# SPDX-License-Identifier: AGPL-3.0-only

defmodule Pleroma.SafeZip do
  @moduledoc """
  Wraps the subset of Erlang's zip module we’d like to use
  but enforces path-traversal safety everywhere and other checks.

  For convenience almost all functions accept both elixir strings and charlists,
  but output elixir strings themselves. However, this means the input parameter type
  can no longer be used to distinguish archive file paths from archive binary data in memory,
  thus where needed both a _data and _file variant are provided.
  """

  @type text() :: String.t() | [char()]

  defp safe_path?(path) do
    # Path accepts elixir’s chardata()
    case Path.safe_relative(path) do
      {:ok, _} -> true
      _ -> false
    end
  end

  defp safe_type?(file_type) do
    if file_type in [:regular, :directory] do
      true
    else
      false
    end
  end

  defp checked_entries(archive, opts) do
    {max_size, zip_opts} = Keyword.pop(opts, :max_uncompressed_size, :infinity)

    with {:ok, table} <- :zip.table(archive, zip_opts),
         :ok <- check_uncompressed_size(table, max_size) do
      Enum.reduce_while(table, {:ok, []}, fn
        {:zip_comment, _}, acc ->
          {:cont, acc}

        {:zip_file, path, info, _, _, _} = entry, {:ok, entries} = acc ->
          type = elem(info, 2)

          cond do
            not safe_type?(type) ->
              {:halt, {:error, "Potentially unsafe file type in ZIP at: #{path}"}}

            not safe_path?(path) ->
              {:halt, {:error, "Unsafe path in ZIP: #{path}"}}

            type == :regular ->
              {:cont, {:ok, [entry | entries]}}

            true ->
              {:cont, acc}
          end

        _, _ ->
          {:halt, {:error, "Unknown ZIP record type"}}
      end)
    end
  end

  defp check_uncompressed_size(_table, :infinity), do: :ok

  defp check_uncompressed_size(table, max_size) do
    total =
      Enum.reduce(table, 0, fn
        {:zip_file, _, info, _, _, _}, size -> size + elem(info, 1)
        _, size -> size
      end)

    check_size(total, max_size)
  end

  defp check_size(total, max_size) do
    if total > max_size do
      limit =
        if rem(max_size, 1024 * 1024) == 0,
          do: "#{div(max_size, 1024 * 1024)} MB",
          else: "#{max_size} bytes"

      {:error, "ZIP uncompressed size exceeds #{limit}."}
    else
      :ok
    end
  end

  @spec check_safe_file_list([text()], text()) :: :ok | {:error, term()}
  defp check_safe_file_list([], _), do: :ok

  defp check_safe_file_list([path | tail], cwd) do
    with {_, true} <- {:path, safe_path?(path)},
         {_, {:ok, fstat}} <- {:stat, File.stat(Path.expand(path, cwd))},
         {_, true} <- {:type, safe_type?(fstat.type)} do
      check_safe_file_list(tail, cwd)
    else
      {:path, _} ->
        {:error, "Unsafe path escaping cwd: #{path}"}

      {:stat, e} ->
        {:error, "Unable to check file type of #{path}: #{inspect(e)}"}

      {:type, _} ->
        {:error, "Unsafe type at #{path}"}
    end
  end

  defp check_safe_file_list(_, _), do: {:error, "Malformed file_list"}

  @doc """
  Checks whether the archive data contais file entries for all paths from fset

  Note this really only accepts entries corresponding to regular _files_,
  if a path is contained as for example an directory, this does not count as a match.
  """
  @spec contains_all_data?(binary(), MapSet.t()) :: true | false
  def contains_all_data?(archive_data, fset) do
    with {:ok, table} <- :zip.table(archive_data) do
      remaining =
        Enum.reduce(table, fset, fn
          {:zip_file, path, info, _comment, _offset, _comp_size}, fset ->
            if elem(info, 2) == :regular do
              MapSet.delete(fset, path)
            else
              fset
            end

          _, _ ->
            fset
        end)
        |> MapSet.size()

      if remaining == 0, do: true, else: false
    else
      _ -> false
    end
  end

  @doc """
  List all file entries in ZIP, or error if invalid or unsafe.

  `:max_uncompressed_size` optionally checks the total declared uncompressed size.
  Listing and extraction default to unlimited size.

  Note this really only lists regular files, no directories, ZIP comments or other types!
  """
  @spec list_dir_file(text(), keyword()) :: {:ok, [String.t()]} | {:error, reason :: term()}
  def list_dir_file(archive, opts \\ []) do
    with {:ok, entries} <- checked_entries(to_charlist(archive), opts) do
      {:ok, Enum.map(entries, fn {:zip_file, path, _, _, _, _} -> to_string(path) end)}
    end
  end

  defp stringify_zip({:ok, {fname, data}}), do: {:ok, {to_string(fname), data}}
  defp stringify_zip({:ok, fname}), do: {:ok, to_string(fname)}
  defp stringify_zip(ret), do: ret

  @spec zip(text(), text(), [text()], boolean()) ::
          {:ok, file_name :: String.t()}
          | {:ok, {file_name :: String.t(), file_data :: binary()}}
          | {:error, reason :: term()}
  def zip(name, file_list, cwd, memory \\ false) do
    opts = [{:cwd, to_charlist(cwd)}]
    opts = if memory, do: [:memory | opts], else: opts

    with :ok <- check_safe_file_list(file_list, cwd) do
      file_list = for f <- file_list, do: to_charlist(f)
      name = to_charlist(name)
      stringify_zip(:zip.zip(name, file_list, opts))
    end
  end

  @spec unzip_file(text(), text(), [text()] | nil, keyword()) ::
          {:ok, [String.t()]}
          | {:error, reason :: term()}
          | {:error, {name :: text(), reason :: term()}}
  def unzip_file(archive, target_dir, file_list \\ nil, opts \\ []) do
    do_unzip(to_charlist(archive), to_charlist(target_dir), file_list, opts)
  end

  @spec unzip_data(binary(), text(), [text()] | nil, keyword()) ::
          {:ok, [String.t()]}
          | {:error, reason :: term()}
          | {:error, {name :: text(), reason :: term()}}
  def unzip_data(archive, target_dir, file_list \\ nil, opts \\ []) do
    do_unzip(archive, to_charlist(target_dir), file_list, opts)
  end

  defp stringify_unzip({:ok, [{_fname, _data} | _] = filebinlist}),
    do: {:ok, Enum.map(filebinlist, fn {fname, data} -> {to_string(fname), data} end)}

  defp stringify_unzip({:ok, [_fname | _] = filelist}),
    do: {:ok, Enum.map(filelist, fn fname -> to_string(fname) end)}

  defp stringify_unzip({:error, {fname, term}}), do: {:error, {to_string(fname), term}}
  defp stringify_unzip(ret), do: ret

  @spec do_unzip(binary() | [char()], text(), [text()] | nil, keyword()) ::
          {:ok, [String.t()]}
          | {:error, reason :: term()}
          | {:error, {name :: text(), reason :: term()}}
  defp do_unzip(archive, target_dir, file_list, safety_opts) do
    with {:ok, entries} <- checked_entries(archive, safety_opts) do
      case Keyword.get(safety_opts, :max_uncompressed_size, :infinity) do
        :infinity ->
          opts = [cwd: target_dir]

          opts =
            if file_list != nil,
              do: Keyword.put(opts, :file_list, Enum.map(file_list, &to_charlist/1)),
              else: opts

          stringify_unzip(:zip.unzip(archive, opts))

        max_size ->
          unzip_bounded(archive, to_string(target_dir), file_list, entries, max_size)
      end
    end
  end

  @chunk_size 16 * 1024

  # Internal streaming primitive, exposed for testing the write bound directly.
  @doc false
  def write_bounded_entry(chunks, output, method, total, max_size) do
    case method do
      0 ->
        Enum.reduce_while(chunks, {:ok, total}, fn chunk, state ->
          continue_write(write_chunk(chunk, output, state, max_size))
        end)

      8 ->
        z = :zlib.open()

        try do
          :ok = :zlib.inflateInit(z, -15)

          result =
            Enum.reduce_while(chunks, {:ok, total}, fn chunk, state ->
              continue_write(inflate_chunk(z, chunk, output, state, max_size))
            end)

          case result do
            {:ok, _} ->
              :ok = :zlib.inflateEnd(z)
              result

            error ->
              error
          end
        catch
          :error, reason -> {:error, reason}
        after
          :zlib.close(z)
        end

      _ ->
        {:error, :unsupported_compression}
    end
  end

  defp continue_write({:ok, _} = state), do: {:cont, state}
  defp continue_write(error), do: {:halt, error}

  defp inflate_chunk(z, input, output, state, max_size) do
    {status, chunk} = :zlib.safeInflate(z, input)

    with {:ok, _} = state <- write_chunk(chunk, output, state, max_size) do
      case status do
        :continue -> inflate_chunk(z, <<>>, output, state, max_size)
        :finished -> state
      end
    end
  end

  defp write_chunk(chunk, output, {:ok, total}, max_size) do
    total = total + IO.iodata_length(chunk)

    with :ok <- check_size(total, max_size),
         :ok <- IO.binwrite(output, chunk) do
      {:ok, total}
    end
  end

  defp read_at(archive, offset, size) when is_binary(archive) do
    if offset + size <= byte_size(archive),
      do: {:ok, binary_part(archive, offset, size)},
      else: {:error, :unexpected_eof}
  end

  defp read_at(archive, offset, size) do
    case :file.pread(archive, offset, size) do
      {:ok, data} when byte_size(data) == size -> {:ok, data}
      {:ok, _} -> {:error, :unexpected_eof}
      :eof -> {:error, :unexpected_eof}
      error -> error
    end
  end

  defp compressed_chunks(archive, offset, size) do
    Stream.unfold({offset, size}, fn
      {_, 0} ->
        nil

      {offset, remaining} ->
        size = min(remaining, @chunk_size)

        case read_at(archive, offset, size) do
          {:ok, chunk} -> {chunk, {offset + size, remaining - size}}
          {:error, reason} -> throw({:zip_error, reason})
        end
    end)
  end

  defp extract_entry(archive, {:zip_file, _, _, _, offset, size}, target, total, max_size) do
    with {:ok, header} <- read_at(archive, offset, 30),
         <<0x04034B50::little-32, _version::little-16, flags::little-16, method::little-16,
           _::binary-size(16), name_size::little-16, extra_size::little-16>> <- header,
         true <- Bitwise.band(flags, 1) == 0 do
      data_offset = offset + 30 + name_size + extra_size

      with :ok <- Pleroma.Backports.mkdir_p(Path.dirname(target)),
           {:ok, output} <- File.open(target, [:write, :binary]) do
        try do
          chunks = compressed_chunks(archive, data_offset, size)

          write_bounded_entry(chunks, output, method, total, max_size)
        after
          File.close(output)
        end
      end
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_local_header}
    end
  end

  defp with_archive(archive, fun) when is_binary(archive), do: fun.(archive)

  defp with_archive(archive, fun) do
    with {:ok, input} <- :file.open(archive, [:read, :binary, :raw]) do
      try do
        fun.(input)
      after
        :file.close(input)
      end
    end
  end

  # Metadata is only an early check. Bound actual writes across all entries
  # before publishing anything, and always remove staging files on failure.
  defp unzip_bounded(archive, target_dir, file_list, entries, max_size) do
    with {:ok, tmp_dir} <- Pleroma.Utils.tmp_dir("safe_zip") do
      try do
        selected = if file_list, do: MapSet.new(file_list, &to_string/1)

        result =
          with_archive(archive, fn input ->
            entries
            |> Enum.reverse()
            |> Enum.reduce_while({:ok, 0, []}, fn {:zip_file, name, _, _, _, _} = entry,
                                                  {:ok, total, paths} = acc ->
              path = to_string(name)

              if is_nil(selected) or MapSet.member?(selected, path) do
                with {:ok, output} <- Path.safe_relative(path, tmp_dir),
                     target = Path.join(tmp_dir, output),
                     {:ok, total} <- extract_entry(input, entry, target, total, max_size) do
                  {:cont, {:ok, total, [output | paths]}}
                else
                  :error -> {:halt, {:error, "Unsafe path in ZIP: #{path}"}}
                  error -> {:halt, error}
                end
              else
                {:cont, acc}
              end
            end)
          end)

        with {:ok, _, paths} <- result do
          paths
          |> Enum.uniq()
          |> Enum.reduce_while({:ok, []}, fn path, {:ok, written} ->
            target = Path.join(target_dir, path)

            with :ok <- Pleroma.Backports.mkdir_p(Path.dirname(target)),
                 :ok <- move(Path.join(tmp_dir, path), target) do
              {:cont, {:ok, [target | written]}}
            else
              error -> {:halt, error}
            end
          end)
          |> case do
            {:ok, written} -> {:ok, Enum.reverse(written)}
            error -> error
          end
        end
      catch
        {:zip_error, reason} -> {:error, reason}
      after
        File.rm_rf(tmp_dir)
      end
    end
  end

  defp move(source, target) do
    case file_system().rename(source, target) do
      {:error, :exdev} -> copy_then_rename(source, target)
      result -> result
    end
  end

  defp copy_then_rename(source, target) do
    suffix = Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)
    pending = Path.join(Path.dirname(target), ".safe_zip-#{suffix}")

    with {:ok, :ok} <- File.open(pending, [:write, :exclusive], fn _ -> :ok end) do
      try do
        with :ok <- file_system().cp(source, pending),
             do: file_system().rename(pending, target)
      after
        File.rm(pending)
      end
    end
  end

  defp file_system,
    do: Application.get_env(:pleroma, :file_system_impl, Pleroma.FileSystem.Impl)
end
