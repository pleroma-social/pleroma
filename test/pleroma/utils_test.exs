# Pleroma: A lightweight social networking server
# Copyright © 2017-2022 Pleroma Authors <https://pleroma.social/>
# SPDX-License-Identifier: AGPL-3.0-only

defmodule Pleroma.UtilsTest do
  use ExUnit.Case, async: true

  describe "tmp_dir/1" do
    test "returns a private temporary directory" do
      {:ok, path} = Pleroma.Utils.tmp_dir("emoji")
      on_exit(fn -> File.rmdir!(path) end)
      assert Path.dirname(path) == System.tmp_dir!()
      assert String.starts_with?(Path.basename(path), "emoji-")
      assert Bitwise.band(File.stat!(path).mode, 0o777) == 0o700
    end
  end
end
