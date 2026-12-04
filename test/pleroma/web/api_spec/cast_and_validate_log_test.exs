# Pleroma: A lightweight social networking server
# Copyright © 2017-2026 Pleroma Authors <https://pleroma.social/>
# SPDX-License-Identifier: AGPL-3.0-only

defmodule Pleroma.Web.ApiSpec.CastAndValidateLogTest do
  use Pleroma.Web.ConnCase, async: false

  import ExUnit.CaptureLog

  test "a refused registration logs without its password" do
    clear_config([:instance, :registrations_open], true)
    clear_config([Pleroma.Web.ApiSpec.CastAndValidate, :strict], false)

    log =
      capture_log(fn ->
        conn =
          build_conn()
          |> put_req_header("content-type", "application/json")
          |> post("/api/v1/accounts", %{
            "password" => "PASSWORD-IN-PARAMS",
            "agreement" => true
          })

        assert %{"error" => error} = json_response(conn, 400)
        assert error =~ "username"
      end)

    assert log =~ "request denied to /api/v1/accounts"
    refute log =~ "PASSWORD-IN-PARAMS"
    assert log =~ ~r/request denied to \/api\/v1\/accounts[^\n]*"password" => "\[FILTERED\]"/
  end
end
