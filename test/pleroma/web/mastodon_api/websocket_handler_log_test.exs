# Pleroma: A lightweight social networking server
# Copyright © 2017-2026 Pleroma Authors <https://pleroma.social/>
# SPDX-License-Identifier: AGPL-3.0-only

defmodule Pleroma.Web.MastodonAPI.WebsocketHandlerLogTest do
  use Pleroma.DataCase, async: false

  import ExUnit.CaptureLog

  alias Pleroma.Web.MastodonAPI.WebsocketHandler

  setup do
    level = Logger.level()
    Logger.configure(level: :debug)
    on_exit(fn -> Logger.configure(level: level) end)
  end

  test "a refused connect logs without the access token" do
    log =
      capture_log([level: :debug], fn ->
        assert {:error, :unauthorized} =
                 WebsocketHandler.connect(%{
                   params: %{"access_token" => "TOKEN-IN-PARAMS", "stream" => "user"},
                   connect_info: %{sec_websocket_headers: %{}}
                 })
      end)

    assert log =~ "authentication error"
    refute log =~ "TOKEN-IN-PARAMS"
  end

  test "an unknown or unparsable client event logs without a token in it" do
    state = %{user: nil, topics: [], oauth_token: nil, count: 0, timer: nil}

    log =
      capture_log(fn ->
        WebsocketHandler.handle_in(
          {~s({"type":"bogus","access_token":"TOKEN-IN-EVENT"}), [opcode: :text]},
          state
        )

        WebsocketHandler.handle_in({~s({"token":"TOKEN-IN-FRAME"), [opcode: :text]}, state)
        WebsocketHandler.handle_in({"TOKEN-IN-BINARY", [opcode: :binary]}, state)
      end)

    assert log =~ "unknown event"
    assert log =~ "non-JSON event"
    refute log =~ "TOKEN-IN-EVENT"
    refute log =~ "TOKEN-IN-FRAME"
    refute log =~ "TOKEN-IN-BINARY"
  end
end
