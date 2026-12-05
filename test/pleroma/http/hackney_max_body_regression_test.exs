# Pleroma: A lightweight social networking server
# Copyright © 2017-2022 Pleroma Authors <https://pleroma.social/>
# SPDX-License-Identifier: AGPL-3.0-only

# Hackney 4 ignores `with_body` and always returns a fully read binary, so
# `Tesla.Adapter.Hackney` never reaches the clause that honours `:max_body`.
# Hackney 4.9 enforces `max_body` itself while reading (CVE-2026-97200);
# Pleroma.Tesla.Middleware.MaxBody stays as the check for every adapter. These
# exercise both against the real adapter.
defmodule Pleroma.HTTP.HackneyMaxBodyRegressionTest do
  use ExUnit.Case, async: false

  alias Pleroma.HTTP.AdapterHelper.Hackney, as: HackneyAdapterHelper
  alias Pleroma.Tests.RawServer

  @body_bytes 64 * 1024

  setup do
    {:ok, _} = Application.ensure_all_started(:hackney)

    server =
      RawServer.start_http(fn conn, request ->
        body = :binary.copy("x", @body_bytes)
        headers = [{"Content-Type", "text/plain"}]

        case request.target do
          # No Content-Length, so only the body-size check can catch this.
          "/chunked" -> RawServer.respond_chunked(conn, [body], headers)
          _ -> RawServer.respond(conn, 200, headers, body)
        end
      end)

    {:ok, server: server}
  end

  defp request(url, extra_opts) do
    adapter_opts =
      HackneyAdapterHelper.options(
        [pool: :media, proxy: false] ++ extra_opts,
        URI.parse(url)
      )

    client =
      Tesla.client(
        [Tesla.Middleware.FollowRedirects, Pleroma.Tesla.Middleware.MaxBody],
        Tesla.Adapter.Hackney
      )

    Tesla.request(client, method: :get, url: url, opts: [adapter: adapter_opts])
  end

  test "a body over max_body is refused", %{server: server} do
    assert {:error, :body_too_large} =
             request("#{server.base_url}/big", max_body: 1024)
  end

  # Without a Content-Length the header pre-check cannot fire, so only a size
  # check on the body can refuse this.
  test "a chunked body over max_body is refused on size alone", %{server: server} do
    assert {:error, :body_too_large} =
             request("#{server.base_url}/chunked", max_body: 1024)
  end

  test "a body under max_body is returned", %{server: server} do
    assert {:ok, %Tesla.Env{status: 200, body: body}} =
             request("#{server.base_url}/big", max_body: @body_bytes * 2)

    assert byte_size(body) == @body_bytes
  end

  test "without max_body the body is returned", %{server: server} do
    assert {:ok, %Tesla.Env{status: 200, body: body}} = request("#{server.base_url}/big", [])
    assert byte_size(body) == @body_bytes
  end

  # Hackney 4.0 to 4.8 read the whole body whatever `max_body` said; 4.9
  # stops reading once the body goes over it (CVE-2026-97200). Should this
  # start failing, the hackney pin has gone back to a version without the fix.
  test "the bare adapter enforces max_body", %{server: server} do
    url = "#{server.base_url}/chunked"

    adapter_opts =
      HackneyAdapterHelper.options(
        [pool: :media, proxy: false, max_body: 1024],
        URI.parse(url)
      )

    client = Tesla.client([], Tesla.Adapter.Hackney)

    assert {:error, :body_too_large} =
             Tesla.request(client, method: :get, url: url, opts: [adapter: adapter_opts])
  end
end
