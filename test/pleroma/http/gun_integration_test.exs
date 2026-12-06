# Pleroma: A lightweight social networking server
# Copyright © 2017-2022 Pleroma Authors <https://pleroma.social/>
# SPDX-License-Identifier: AGPL-3.0-only

defmodule Pleroma.HTTP.GunIntegrationTest do
  use ExUnit.Case, async: false
  use Pleroma.Tests.Helpers

  alias Pleroma.HTTP.Guard
  alias Pleroma.Tesla.Middleware.ConnectionPool
  alias Pleroma.Tests.RawProxy
  alias Pleroma.Tests.RawServer

  defmodule GuardResolver do
    def getaddrs(host) do
      answers = Pleroma.Config.get([__MODULE__, :answers], %{})
      Map.get(answers, to_string(host), {:error, :nxdomain})
    end
  end

  setup do
    clear_config([Pleroma.Gun], Pleroma.Gun.API)
    clear_config([:connections_pool, :max_idle_time], 1_000)

    origin = start_tls_origin(self())
    connect_proxy = RawProxy.start_connect(proxy_opts(require_auth: true))
    forward_proxy = start_forward_proxy(self())
    socks_proxy = RawProxy.start_socks5(proxy_opts())

    {:ok,
     origin: origin,
     connect_proxy: connect_proxy,
     forward_proxy: forward_proxy,
     socks_proxy: socks_proxy}
  end

  test "requests HTTPS directly on a non-standard port", %{origin: origin} do
    assert {:ok, %Tesla.Env{status: 200, body: "ok"}} = request(origin.base_url <> "/final")
  end

  test "follows redirects through an authenticated CONNECT proxy", %{
    origin: origin,
    connect_proxy: proxy
  } do
    proxy_opts = [
      proxy: {~c"127.0.0.1", proxy.port},
      proxy_auth: {"alice", "secret"}
    ]

    assert {:ok, %Tesla.Env{status: 200, body: "ok"}} =
             request(origin.base_url <> "/redirect", proxy_opts, true)

    expected = "Basic " <> Base.encode64("alice:secret")
    assert_receive {:connect_proxy, ^expected, "127.0.0.1", origin_port}
    assert origin_port == origin.port
  end

  test "requests through an authenticated CONNECT proxy", %{
    origin: origin,
    connect_proxy: proxy
  } do
    proxy_opts = [
      proxy: {~c"127.0.0.1", proxy.port},
      proxy_auth: {"alice", "secret"}
    ]

    result = request(origin.base_url <> "/final", proxy_opts)

    expected = "Basic " <> Base.encode64("alice:secret")
    assert_receive {:connect_proxy, ^expected, "127.0.0.1", origin_port}
    assert origin_port == origin.port
    assert worker_protocol(origin.port) == :http
    assert_receive {:origin_request, "/final"}
    assert {:ok, %Tesla.Env{status: 200, body: "ok"}} = result
  end

  test "requests HTTP through a forwarding proxy", %{forward_proxy: proxy} do
    proxy_opts = [proxy: {~c"127.0.0.1", proxy.port}]
    url = "http://origin.example:8080/final?key=value"

    assert {:ok, %Tesla.Env{status: 200, body: "ok"}} = request(url, proxy_opts)

    assert_receive {:forward_proxy, ^url, "origin.example:8080", nil}
  end

  test "authenticates HTTP requests to a forwarding proxy", %{forward_proxy: proxy} do
    proxy_opts = [
      proxy: {~c"127.0.0.1", proxy.port},
      proxy_auth: {"alice", "secret"}
    ]

    url = "http://origin.example/final"
    assert {:ok, %Tesla.Env{status: 200, body: "ok"}} = request(url, proxy_opts)

    expected = "Basic " <> Base.encode64("alice:secret")
    assert_receive {:forward_proxy, ^url, "origin.example", ^expected}
  end

  describe "guarded proxy requests" do
    setup %{origin: origin} do
      adapter = Application.fetch_env!(:tesla, :adapter)
      Application.put_env(:tesla, :adapter, Tesla.Adapter.Gun)
      on_exit(fn -> Application.put_env(:tesla, :adapter, adapter) end)

      clear_config([Guard.TestResolver, :delegate], GuardResolver)

      clear_config([GuardResolver, :answers], %{
        "localhost" => {:ok, [{127, 0, 0, 1}, {127, 0, 0, 3}]},
        "allowed.invalid" => {:ok, [{127, 0, 0, 1}]},
        "blocked.invalid" => {:ok, [{127, 0, 0, 2}]}
      })

      clear_config([Guard, :allow], ["https://localhost:#{origin.port}"])
      :ok
    end

    for {proxy_key, proxy_type, prefix} <- [
          {:connect_proxy, :connect, {~c"127.0.0.1"}},
          {:socks_proxy, :socks5, {:socks5, ~c"127.0.0.1"}}
        ] do
      test "sends the URL host to a guarded #{proxy_type} tunnel",
           %{origin: origin} = context do
        proxy = Map.fetch!(context, unquote(proxy_key))

        opts = [
          proxy:
            Tuple.insert_at(
              unquote(Macro.escape(prefix)),
              tuple_size(unquote(Macro.escape(prefix))),
              proxy.port
            ),
          proxy_auth: {"alice", "secret"},
          tls_opts: [verify: :verify_none],
          connect_timeout: 2_000,
          recv_timeout: 2_000
        ]

        origin_port = origin.port
        authority = "localhost:#{origin_port}"

        assert {:ok, %Tesla.Env{status: 200, body: "ok"}} =
                 Pleroma.HTTP.get("https://#{authority}/final", [], opts)

        assert_tunnel_destination(unquote(proxy_type), "localhost", origin_port)
        assert_received {:origin_headers, "/final", headers}
        assert RawServer.header(headers, "host") == authority
      end
    end

    test "a tunnel to a name that resolves to a private address is refused before the tunnel opens",
         context do
      url = "https://blocked.invalid:#{context.origin.port}/final"

      for proxy <- [
            {~c"127.0.0.1", context.connect_proxy.port},
            {:socks5, ~c"127.0.0.1", context.socks_proxy.port}
          ] do
        assert {:error, {:blocked_destination, :private_address}} =
                 Pleroma.HTTP.get(url, [], proxy: proxy)
      end

      refute_received {:connect_proxy, _, _, _}
      refute_received {:socks5_proxy, _, _, _, _}
      refute_received {:origin_request, _}
    end

    test "a tunnel is reused across local answer sets and checked on every request", %{
      origin: origin,
      socks_proxy: proxy
    } do
      opts = [proxy: {:socks5, ~c"127.0.0.1", proxy.port}, tls_opts: [verify: :verify_none]]
      url = "https://localhost:#{origin.port}/final"
      port = origin.port

      assert {:ok, %Tesla.Env{status: 200}} = Pleroma.HTTP.get(url, [], opts)
      assert_received {:socks5_proxy, nil, nil, _, ^port}

      Pleroma.Config.put([GuardResolver, :answers], %{"localhost" => {:ok, [{127, 0, 0, 1}]}})

      assert {:ok, %Tesla.Env{status: 200}} = Pleroma.HTTP.get(url, [], opts)
      refute_received {:socks5_proxy, _, _, _, _}

      clear_config([Guard, :allow], [])

      assert {:error, {:blocked_destination, :private_address}} = Pleroma.HTTP.get(url, [], opts)
      refute_received {:socks5_proxy, _, _, _, _}
    end

    # A forwarding proxy rebuilds Host from the request target (RFC 9112 3.2.2), so the target keeps
    # the URL's authority; the address is checked before the request is sent.
    test "a forward proxy refuses a suffix host with a private local answer" do
      parent = self()
      origin = start_http_origin(parent)
      proxy = start_forward_proxy(parent, origin.port)

      opts = [proxy: {~c"127.0.0.1", proxy.port}]
      authority = "allowed.invalid:#{origin.port}"
      clear_config([Guard, :allow], ["http://#{authority}"])
      target = "http://#{authority}/final?key=value"
      onion_url = "http://hidden.onion:#{origin.port}/final"

      answers = Pleroma.Config.get([GuardResolver, :answers])

      Pleroma.Config.put(
        [GuardResolver, :answers],
        Map.put(answers, "hidden.onion", {:ok, [{127, 0, 0, 1}]})
      )

      assert {:error, {:blocked_destination, :private_address}} =
               Pleroma.HTTP.get("http://blocked.invalid:#{origin.port}/final", [], opts)

      refute_received {:forward_proxy, _, _, _}
      refute_received {:http_origin, _, _}

      assert {:ok, %Tesla.Env{status: 200, body: "ok"}} =
               Pleroma.HTTP.get("http://#{authority}/final?key=value", [], opts)

      assert_received {:forward_proxy, ^target, ^authority, nil}
      assert_received {:http_origin, "/final?key=value", ^authority}

      assert {:error, {:blocked_destination, :private_address}} =
               Pleroma.HTTP.get(onion_url, [], opts)

      refute_received {:forward_proxy, ^onion_url, _, _}
      refute_received {:http_origin, _, _}
    end

    test "a SOCKS5 tunnel receives an unresolved suffix host by name", %{
      origin: origin,
      socks_proxy: proxy
    } do
      opts = [proxy: {:socks5, ~c"127.0.0.1", proxy.port}, tls_opts: [verify: :verify_none]]
      url = "https://hidden.onion:#{origin.port}/final"
      port = origin.port

      assert {:ok, %Tesla.Env{status: 200, body: "ok"}} = Pleroma.HTTP.get(url, [], opts)
      assert_received {:socks5_proxy, nil, nil, "hidden.onion", ^port}
      assert_received {:origin_request, "/final"}
    end

    test "Gun refuses proxy-only lookup failures on forward and tunneled routes", context do
      for {url, proxy} <- [
            {"http://unresolved.invalid/", {~c"127.0.0.1", context.forward_proxy.port}},
            {"https://unresolved.invalid/", {~c"127.0.0.1", context.connect_proxy.port}},
            {"http://unresolved.invalid/", {:socks5, ~c"127.0.0.1", context.socks_proxy.port}}
          ] do
        assert {:error, :nxdomain} = Pleroma.HTTP.get(url, [], proxy: proxy, connect_timeout: 500)
      end

      refute_received {:forward_proxy, _, _, _}
      refute_received {:connect_proxy, _, _, _}
      refute_received {:socks5_proxy, _, _, _, _}
    end

    # A reused forwarding socket gets a fresh decision for each request.
    test "checks each request on a reused forward proxy socket", %{forward_proxy: proxy} do
      opts = [proxy: {~c"127.0.0.1", proxy.port}]
      url = "http://allowed.invalid:8080"

      Pleroma.Config.put([GuardResolver, :answers], %{
        "allowed.invalid" => {:ok, [{93, 184, 216, 34}]}
      })

      assert {:ok, %Tesla.Env{status: 200}} = Pleroma.HTTP.get(url <> "/first", [], opts)
      assert_received {:forward_proxy_socket, _, socket}

      Pleroma.Config.put([GuardResolver, :answers], %{
        "allowed.invalid" => {:ok, [{93, 184, 216, 35}]}
      })

      assert {:ok, %Tesla.Env{status: 200}} = Pleroma.HTTP.get(url <> "/next", [], opts)
      assert_received {:forward_proxy_socket, target, ^socket}

      Pleroma.Config.put([GuardResolver, :answers], %{
        "allowed.invalid" => {:ok, [{127, 0, 0, 2}]}
      })

      result = Pleroma.HTTP.get(url <> "/blocked", [], opts)

      assert {:error, {:blocked_destination, :private_address}} = result
      refute_received {:forward_proxy_socket, _, _}
      assert target == "http://allowed.invalid:8080/next"
    end
  end

  defp assert_tunnel_destination(:connect, host, port) do
    assert_received {:connect_proxy, _, ^host, ^port}
  end

  defp assert_tunnel_destination(:socks5, host, port) do
    assert_received {:socks5_proxy, "alice", "secret", ^host, ^port}
  end

  test "opens a request-ready authenticated CONNECT tunnel", %{
    origin: origin,
    connect_proxy: proxy
  } do
    uri = URI.parse(origin.base_url <> "/final")

    opts = [
      proxy: {~c"127.0.0.1", proxy.port},
      proxy_auth: {"alice", "secret"},
      tls_opts: [verify: :verify_none],
      connect_timeout: 2_000
    ]

    assert {:ok, conn, :http, tunnel} = Pleroma.Gun.Conn.open(uri, opts)
    stream = :gun.get(conn, "/final", [], %{tunnel: tunnel})
    assert {:response, :nofin, 200, _headers} = :gun.await(conn, stream, 2_000)
    assert {:ok, "ok"} = :gun.await_body(conn, stream, 2_000)
    :gun.close(conn)
  end

  test "streams chunks through an authenticated CONNECT tunnel", %{
    origin: origin,
    connect_proxy: proxy
  } do
    proxy_opts = [
      proxy: {~c"127.0.0.1", proxy.port},
      proxy_auth: {"alice", "secret"}
    ]

    assert {:ok, %Tesla.Env{status: 200, body: client}} =
             request_chunks(origin.base_url <> "/chunks", proxy_opts)

    assert collect_chunks(client) == "hello"
    assert :ok = Pleroma.Gun.ConnectionPool.release_conn(client.pid)
  end

  test "discards an unfinished HTTP/1 redirect stream before following it", %{
    origin: origin,
    connect_proxy: proxy
  } do
    proxy_opts = [
      proxy: {~c"127.0.0.1", proxy.port},
      proxy_auth: {"alice", "secret"}
    ]

    assert {:ok, %Tesla.Env{status: 200, body: client}} =
             request_chunks(origin.base_url <> "/redirect_chunks", proxy_opts, true)

    assert collect_chunks(client) == "hello"
    assert :ok = Pleroma.Gun.ConnectionPool.release_conn(client.pid)

    expected = "Basic " <> Base.encode64("alice:secret")
    assert_receive {:connect_proxy, ^expected, "127.0.0.1", _port}
    assert_receive {:connect_proxy, ^expected, "127.0.0.1", _port}
  end

  test "uploads multipart bodies through an authenticated CONNECT tunnel", %{
    origin: origin,
    connect_proxy: proxy
  } do
    proxy_opts = [
      proxy: {~c"127.0.0.1", proxy.port},
      proxy_auth: {"alice", "secret"}
    ]

    multipart = Tesla.Multipart.new() |> Tesla.Multipart.add_field("name", "value")

    assert {:ok, %Tesla.Env{status: 200}} =
             request_multipart(origin.base_url <> "/upload", multipart, proxy_opts)

    assert_receive {:origin_headers, "/upload", headers}
    assert String.downcase(headers) =~ "content-type: multipart/form-data;"
    assert_receive {:origin_body, "/upload", body}
    assert body =~ "name=\"name\""
    assert body =~ "value"
  end

  test "uploads streamed bodies through an authenticated CONNECT tunnel", %{
    origin: origin,
    connect_proxy: proxy
  } do
    proxy_opts = [
      proxy: {~c"127.0.0.1", proxy.port},
      proxy_auth: {"alice", "secret"}
    ]

    body = Stream.map(["streamed", "-body"], & &1)

    assert {:ok, %Tesla.Env{status: 200}} =
             request_stream(origin.base_url <> "/upload", body, proxy_opts)

    assert_receive {:origin_body, "/upload", "streamed-body"}
  end

  test "discards a partial HTTP/1 upload when body enumeration raises", %{origin: origin} do
    body =
      Stream.map(["partial", "raise"], fn
        "raise" -> raise "upload failed"
        part -> part
      end)

    assert_raise RuntimeError, "upload failed", fn ->
      request_stream(origin.base_url <> "/upload", body, [])
    end

    assert_receive {:origin_headers, "/upload", _headers}
    assert worker_protocol(origin.port) == nil

    assert {:ok, %Tesla.Env{status: 200, body: "ok"}} = request(origin.base_url <> "/final")
  end

  test "releases the lease when Gun rejects an invalid request header", %{origin: origin} do
    adapter_opts = [
      tls_opts: [verify: :verify_none],
      connect_timeout: 2_000,
      timeout: 2_000
    ]

    client = Tesla.client([ConnectionPool], Tesla.Adapter.Gun)

    assert {:invalid_request_header, "x-test", _message} =
             catch_error(
               Tesla.get(client, origin.base_url <> "/final",
                 headers: [{"x-test", "value\r\nx-injected: true"}],
                 opts: [adapter: adapter_opts]
               )
             )

    assert worker_clients(origin.port) == %{}
    refute_receive {:origin_request, "/final"}
    assert {:ok, %Tesla.Env{status: 200, body: "ok"}} = request(origin.base_url <> "/final")
  end

  test "requests through authenticated SOCKS5 with proxy-side DNS", %{
    origin: origin,
    socks_proxy: proxy
  } do
    proxy_opts = [
      proxy: {:socks5, ~c"127.0.0.1", proxy.port},
      proxy_auth: {"alice", "secret"}
    ]

    url = "https://localhost:#{origin.port}/final"
    assert {:ok, %Tesla.Env{status: 200, body: "ok"}} = request(url, proxy_opts)

    assert_receive {:socks5_proxy, "alice", "secret", "localhost", origin_port}
    assert origin_port == origin.port
  end

  test "requests through unauthenticated SOCKS5 with an IP proxy host", %{
    origin: origin,
    socks_proxy: proxy
  } do
    proxy_opts = [proxy: {:socks5, {127, 0, 0, 1}, proxy.port}]

    assert {:ok, %Tesla.Env{status: 200, body: "ok"}} =
             request(origin.base_url <> "/final", proxy_opts)

    assert_receive {:socks5_proxy, nil, nil, "127.0.0.1", origin_port}
    assert origin_port == origin.port
  end

  test "requests through unauthenticated SOCKS5 with a localhost proxy host", %{
    origin: origin,
    socks_proxy: proxy
  } do
    proxy_opts = [proxy: {:socks5, ~c"localhost", proxy.port}]

    assert {:ok, %Tesla.Env{status: 200, body: "ok"}} =
             request(origin.base_url <> "/final", proxy_opts)

    assert_receive {:socks5_proxy, nil, nil, "127.0.0.1", origin_port}
    assert origin_port == origin.port
  end

  defp request(url, proxy_opts \\ [], follow_redirects \\ false) do
    middleware =
      if follow_redirects do
        [Tesla.Middleware.FollowRedirects, ConnectionPool]
      else
        [ConnectionPool]
      end

    adapter_opts =
      Keyword.merge(
        [tls_opts: [verify: :verify_none], connect_timeout: 2_000, timeout: 2_000],
        proxy_opts
      )

    middleware
    |> Tesla.client(Tesla.Adapter.Gun)
    |> Tesla.get(url, opts: [adapter: adapter_opts])
  end

  defp request_chunks(url, proxy_opts, follow_redirects \\ false) do
    adapter_opts =
      Keyword.merge(
        [
          body_as: :chunks,
          tls_opts: [verify: :verify_none],
          connect_timeout: 2_000,
          timeout: 2_000
        ],
        proxy_opts
      )

    middleware =
      if follow_redirects do
        [Tesla.Middleware.FollowRedirects, ConnectionPool]
      else
        [ConnectionPool]
      end

    middleware
    |> Tesla.client(Tesla.Adapter.Gun)
    |> Tesla.get(url, opts: [adapter: adapter_opts])
  end

  defp request_multipart(url, multipart, proxy_opts) do
    adapter_opts =
      Keyword.merge(
        [tls_opts: [verify: :verify_none], connect_timeout: 2_000, timeout: 2_000],
        proxy_opts
      )

    [ConnectionPool]
    |> Tesla.client(Tesla.Adapter.Gun)
    |> Tesla.post(url, multipart, opts: [adapter: adapter_opts])
  end

  defp request_stream(url, body, proxy_opts) do
    adapter_opts =
      Keyword.merge(
        [tls_opts: [verify: :verify_none], connect_timeout: 2_000, timeout: 2_000],
        proxy_opts
      )

    [ConnectionPool]
    |> Tesla.client(Tesla.Adapter.Gun)
    |> Tesla.post(url, body, opts: [adapter: adapter_opts])
  end

  defp collect_chunks(client, acc \\ "") do
    case Tesla.Adapter.Gun.read_chunk(client.pid, client.stream, client.opts) do
      {:nofin, chunk} -> collect_chunks(client, acc <> chunk)
      {:fin, chunk} -> acc <> chunk
    end
  end

  defp proxy_opts(opts \\ []) do
    [notify: self(), hosts: %{"hidden.onion" => "127.0.0.1"}] ++ opts
  end

  defp start_tls_origin(parent) do
    RawServer.start_http(&serve_origin(&1, &2, parent), tls: true, keep_alive: true)
  end

  defp serve_origin(conn, request, parent) do
    path = request.target
    send(parent, {:origin_request, path})
    send(parent, {:origin_headers, path, request.head})

    case path do
      "/redirect" ->
        RawServer.respond(conn, 302, [{"Location", "/final"}])

      "/redirect_chunks" ->
        RawServer.respond(conn, 302, [{"Location", "/chunks"}], "discard-me")

      "/final" ->
        RawServer.respond(conn, 200, [], "ok")

      "/chunks" ->
        RawServer.respond_chunked(conn, ["hel", "lo"])

      "/upload" ->
        {:ok, body} = RawServer.recv_body(conn, request)
        send(parent, {:origin_body, path, body})
        RawServer.respond(conn, 200, [], "uploaded")

      _ ->
        RawServer.respond(conn, 404, [], "not found")
    end
  end

  defp start_http_origin(parent) do
    RawServer.start_http(fn conn, request ->
      send(parent, {:http_origin, request.target, RawServer.header(request, "host")})
      RawServer.respond(conn, 200, [], "ok")
    end)
  end

  defp start_forward_proxy(parent, origin_port \\ nil) do
    RawServer.start_http(&serve_forward_proxy(&1, &2, parent, origin_port), keep_alive: true)
  end

  defp serve_forward_proxy(conn, request, parent, origin_port) do
    target = request.target

    if String.starts_with?(target, "http://") do
      host = RawServer.header(request, "host")
      auth = RawServer.header(request, "proxy-authorization")
      send(parent, {:forward_proxy, target, host, auth})
      send(parent, {:forward_proxy_socket, target, self()})

      # Any name on the origin's port stands for a name the proxy resolves to the origin.
      case URI.parse(target) do
        %URI{port: ^origin_port, path: path, query: query} ->
          relay_to_http_origin(conn, origin_port, request, path, query)

        _ ->
          RawServer.respond(conn, 200, [], "ok")
      end
    else
      RawServer.respond(%{conn | keep_alive: false}, 403)
      :gen_tcp.close(conn.socket)
    end
  end

  # The forwarding fixture relays only to its registered loopback origin.
  defp relay_to_http_origin(conn, port, request, path, query) do
    origin_form = URI.to_string(%URI{path: path, query: query})
    raw = String.replace_prefix(request.head, "GET #{request.target} ", "GET #{origin_form} ")

    with {:ok, upstream} <- RawProxy.connect_upstream("127.0.0.1", port) do
      RawProxy.tunnel(conn.socket, upstream, raw <> request.rest)
    end
  end

  defp worker_protocol(port) do
    case worker_state(port) do
      nil -> nil
      state -> state.protocol
    end
  end

  defp worker_clients(port) do
    case worker_state(port) do
      nil -> nil
      state -> state.clients
    end
  end

  defp worker_state(port) do
    prefix = "https:127.0.0.1:#{port}:"

    Pleroma.Gun.ConnectionPool
    |> Registry.select([{{:"$1", :"$2", :_}, [], [{{:"$1", :"$2"}}]}])
    |> Enum.find_value(fn {key, worker} ->
      if String.starts_with?(key, prefix), do: :sys.get_state(worker)
    end)
  end
end
