# Pleroma: A lightweight social networking server
# Copyright © 2017-2026 Pleroma Authors <https://pleroma.social/>
# SPDX-License-Identifier: AGPL-3.0-only

defmodule Pleroma.Web.LogFilterParametersTest do
  use ExUnit.Case, async: true

  # Phoenix logs a request's params and a socket connect's params through
  # Phoenix.Logger.filter_values/1, which drops values whose key contains a filtered word.
  test "params that carry credentials are filtered in logs" do
    params = %{
      "token" => "SFMyNTY.credential",
      "access_token" => "abc123",
      "refresh_token" => "def456",
      "client_secret" => "ghi789",
      "password" => "hunter2",
      "stream" => "user"
    }

    filtered = Phoenix.Logger.filter_values(params)

    for key <- ~w(token access_token refresh_token client_secret password) do
      assert filtered[key] == "[FILTERED]", "#{key} was logged"
    end

    assert filtered["stream"] == "user"
  end
end
