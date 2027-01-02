# Pleroma: A lightweight social networking server
# Copyright © 2017-2026 Pleroma Authors <https://pleroma.social/>
# SPDX-License-Identifier: AGPL-3.0-only

defmodule Pleroma.Tests.ZipHelpers do
  @doc "Forges the uncompressed size that the central directory declares for every entry."
  def declare_entry_size(archive, size) do
    archive
    |> :binary.matches(<<0x50, 0x4B, 0x01, 0x02>>)
    |> Enum.reduce(archive, fn {offset, _}, archive ->
      <<prefix::binary-size(offset + 24), _::little-32, suffix::binary>> = archive
      prefix <> <<size::little-32>> <> suffix
    end)
  end
end
