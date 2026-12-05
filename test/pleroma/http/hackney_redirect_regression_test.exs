# Pleroma: A lightweight social networking server
# Copyright © 2017-2022 Pleroma Authors <https://pleroma.social/>
# SPDX-License-Identifier: AGPL-3.0-only

defmodule Pleroma.HTTP.HackneyRedirectRegressionTest do
  use ExUnit.Case, async: false

  alias Pleroma.HTTP.AdapterHelper.Hackney, as: HackneyAdapterHelper
  alias Pleroma.Tests.RawServer

  setup do
    {:ok, _} = Application.ensure_all_started(:hackney)

    server =
      RawServer.start_http(fn conn, request ->
        case request.target do
          "/redirect" -> RawServer.respond(conn, 302, [{"Location", "/final"}])
          "/final" -> RawServer.respond(conn, 200, [], "ok")
          _ -> RawServer.respond(conn, 404, [], "not found")
        end
      end)

    {:ok, server: server}
  end

  test "pooled redirects work with follow_redirect disabled", %{server: server} do
    url = "#{server.base_url}/redirect"
    uri = URI.parse(url)

    adapter_opts =
      HackneyAdapterHelper.options(
        [pool: :media, follow_redirect: false, proxy: false],
        uri
      )

    client = Tesla.client([Tesla.Middleware.FollowRedirects], Tesla.Adapter.Hackney)

    assert {:ok, %Tesla.Env{status: 200, body: "ok"}} =
             Tesla.request(client, method: :get, url: url, opts: [adapter: adapter_opts])
  end
end
