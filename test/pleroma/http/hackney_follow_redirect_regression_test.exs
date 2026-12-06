# Pleroma: A lightweight social networking server
# Copyright © 2017-2022 Pleroma Authors <https://pleroma.social/>
# SPDX-License-Identifier: AGPL-3.0-only

defmodule Pleroma.HTTP.HackneyFollowRedirectRegressionTest do
  use ExUnit.Case, async: false
  use Pleroma.Tests.Helpers

  alias Pleroma.Tests.RawProxy
  alias Pleroma.Tests.RawServer

  setup do
    {:ok, _} = Application.ensure_all_started(:hackney)

    tls_server = RawServer.start_http(&serve/2, tls: true)
    clear_config([Pleroma.HTTP.Guard, :allow], [tls_server.base_url])
    proxy = RawProxy.start_connect()

    {:ok, tls_server: tls_server, proxy: Map.put(proxy, :proxy_url, "127.0.0.1:#{proxy.port}")}
  end

  defp serve(conn, request) do
    case request.target do
      "/closed" ->
        :ok

      "/no_content" ->
        RawServer.respond(conn, 204)

      "/delayed" ->
        Process.sleep(100)
        RawServer.respond(conn, 200, [], "ok")

      "/infinite_redirect" ->
        RawServer.respond(conn, 302, [{"Location", "/infinite_redirect"}])

      "/nested_redirect" ->
        RawServer.respond(conn, 302, [{"Location", "/redirect"}])

      "/redirect" ->
        RawServer.respond(conn, 302, [{"Location", "/final"}])

      "/final" ->
        RawServer.respond(conn, 200, [], "ok")

      _ ->
        RawServer.respond(conn, 404, [], "not found")
    end
  end

  test "redirects work via proxy when hackney follow_redirect is disabled", %{
    tls_server: tls_server,
    proxy: proxy
  } do
    url = "#{tls_server.base_url}/redirect"

    adapter_opts = [
      pool: :media,
      proxy: proxy.proxy_url,
      ssl_options: RawServer.tls_client_opts(),
      connect_timeout: 1_000,
      recv_timeout: 1_000,
      follow_redirect: false,
      force_redirect: false,
      with_body: true
    ]

    client = Tesla.client([Tesla.Middleware.FollowRedirects], Tesla.Adapter.Hackney)

    assert {:ok, %Tesla.Env{status: 200, body: "ok"}} =
             Tesla.request(client, method: :get, url: url, opts: [adapter: adapter_opts])
  end

  test "reverse proxy hackney client follows redirects via proxy without crashing", %{
    tls_server: tls_server,
    proxy: proxy
  } do
    url = "#{tls_server.base_url}/redirect"

    opts = [
      pool: :media,
      proxy: proxy.proxy_url,
      ssl_options: RawServer.tls_client_opts(),
      connect_timeout: 1_000,
      recv_timeout: 1_000,
      follow_redirect: true
    ]

    assert {:ok, 200, _headers, ref} =
             Pleroma.ReverseProxy.Client.Hackney.request(:get, url, [], "", opts)

    assert collect_body(ref) == "ok"
    Pleroma.ReverseProxy.Client.Hackney.close(ref)
  end

  test "hackney reverse proxy follows nested redirects via proxy", %{
    tls_server: tls_server,
    proxy: proxy
  } do
    url = "#{tls_server.base_url}/nested_redirect"

    opts = [
      pool: :media,
      proxy: proxy.proxy_url,
      ssl_options: RawServer.tls_client_opts(),
      connect_timeout: 1_000,
      recv_timeout: 1_000,
      follow_redirect: true
    ]

    assert {:ok, 200, _headers, ref} =
             Pleroma.ReverseProxy.Client.Hackney.request(:get, url, [], "", opts)

    assert collect_body(ref) == "ok"
    Pleroma.ReverseProxy.Client.Hackney.close(ref)
  end

  test "hackney reverse proxy stops following redirects after limit is reached", %{
    tls_server: tls_server,
    proxy: proxy
  } do
    url = "#{tls_server.base_url}/infinite_redirect"

    opts = [
      pool: :media,
      proxy: proxy.proxy_url,
      ssl_options: RawServer.tls_client_opts(),
      connect_timeout: 1_000,
      recv_timeout: 1_000,
      follow_redirect: true
    ]

    assert {:ok, 302, _headers, ref} =
             Pleroma.ReverseProxy.Client.Hackney.request(:get, url, [], "", opts)

    Pleroma.ReverseProxy.Client.Hackney.close(ref)
  end

  test "hackney reverse proxy cancels timed out asynchronous requests", %{
    tls_server: tls_server,
    proxy: proxy
  } do
    url = "#{tls_server.base_url}/delayed"

    opts = [
      pool: :media,
      proxy: proxy.proxy_url,
      ssl_options: RawServer.tls_client_opts(),
      connect_timeout: 1_000,
      recv_timeout: 10,
      follow_redirect: false
    ]

    assert {:error, :timeout} =
             Pleroma.ReverseProxy.Client.Hackney.request(:get, url, [], "", opts)

    refute_receive {:hackney_response, _, _}, 150
  end

  test "hackney reverse proxy normalizes asynchronous connection errors", %{
    tls_server: tls_server,
    proxy: proxy
  } do
    url = "#{tls_server.base_url}/closed"

    opts = [
      pool: :media,
      proxy: proxy.proxy_url,
      ssl_options: RawServer.tls_client_opts(),
      connect_timeout: 1_000,
      recv_timeout: 1_000,
      follow_redirect: false
    ]

    assert {:error, :closed} =
             Pleroma.ReverseProxy.Client.Hackney.request(:get, url, [], "", opts)
  end

  # A pooled connection serving a bodyless response is checked back in by hackney
  # at header time, so stopping that ref afterwards would evict a connection
  # another request may already hold. These go direct rather than through the
  # CONNECT proxy, because a proxy tunnel is never pooled.
  test "hackney reverse proxy marks a pooled bodyless response as already released",
       %{tls_server: tls_server} do
    url = "#{tls_server.base_url}/no_content"

    assert {:ok, 204, _headers, client} =
             Pleroma.ReverseProxy.Client.Hackney.request(
               :get,
               url,
               [],
               "",
               direct_opts()
             )

    assert %{released: true} = client
    assert :done = Pleroma.ReverseProxy.Client.Hackney.stream_body(client)
    assert :ok = Pleroma.ReverseProxy.Client.Hackney.close(client)
  end

  test "hackney reverse proxy still owns a response that carries a body",
       %{tls_server: tls_server} do
    url = "#{tls_server.base_url}/final"

    assert {:ok, 200, _headers, client} =
             Pleroma.ReverseProxy.Client.Hackney.request(
               :get,
               url,
               [],
               "",
               direct_opts()
             )

    refute Map.has_key?(client, :released)
    assert "ok" == collect_body(client)

    # Streaming to the end must stop the conn: hackney only parks it, and this
    # one has no idle timeout and no live owner monitor to reap it.
    refute Process.alive?(client.ref)
  end

  # An unpooled connection is never checked in and parks forever with no idle
  # timeout, so it stays ours to stop even when the response has no body.
  test "hackney reverse proxy still owns a bodyless response over a proxy tunnel", %{
    tls_server: tls_server,
    proxy: proxy
  } do
    url = "#{tls_server.base_url}/no_content"

    opts = Keyword.put(direct_opts(), :proxy, proxy.proxy_url)

    assert {:ok, 204, _headers, client} =
             Pleroma.ReverseProxy.Client.Hackney.request(:get, url, [], "", opts)

    refute Map.has_key?(client, :released)
    Pleroma.ReverseProxy.Client.Hackney.close(client)
  end

  test "hackney reverse proxy still owns a bodyless response when pooling is off", %{
    tls_server: tls_server
  } do
    url = "#{tls_server.base_url}/no_content"

    opts = Keyword.put(direct_opts(), :pool, false)

    assert {:ok, 204, _headers, client} =
             Pleroma.ReverseProxy.Client.Hackney.request(:get, url, [], "", opts)

    refute Map.has_key?(client, :released)
    Pleroma.ReverseProxy.Client.Hackney.close(client)
  end

  # proxy: false so a proxy in the build environment cannot turn these into
  # tunnelled requests, which are never pooled and would defeat the point.
  defp direct_opts do
    [
      pool: :media,
      proxy: false,
      ssl_options: RawServer.tls_client_opts(),
      connect_timeout: 1_000,
      recv_timeout: 1_000,
      follow_redirect: false
    ]
  end

  defp collect_body(ref, acc \\ "") do
    case Pleroma.ReverseProxy.Client.Hackney.stream_body(ref) do
      :done -> acc
      {:ok, data, _ref} -> collect_body(ref, acc <> data)
      {:error, error} -> flunk("stream_body failed: #{inspect(error)}")
    end
  end
end
