# Pleroma: A lightweight social networking server
# Copyright © 2017-2022 Pleroma Authors <https://pleroma.social/>
# SPDX-License-Identifier: AGPL-3.0-only

defmodule Pleroma.Gun.Conn do
  alias Pleroma.Gun

  require Logger

  def open(%URI{} = uri, opts) do
    pool_opts = Pleroma.Config.get([:connections_pool], [])

    opts =
      opts
      |> Enum.into(%{})
      |> Map.put_new(:connect_timeout, pool_opts[:connect_timeout] || 5_000)
      # Under gun's supervisor, a failed connect does not kill the caller
      # through the link. Gun still stops when its owner goes down.
      |> Map.put_new(:supervise, true)
      |> maybe_add_tls_opts(uri)

    guarded_open(uri, opts)
  end

  defp guarded_open(uri, %{proxy: {_, _}} = opts), do: do_open(uri, opts)

  defp guarded_open(uri, %{proxy: {type, _, _}} = opts) when type in [:socks, :socks4, :socks5],
    do: do_open(uri, opts)

  # A guarded direct open requires checked addresses from the pool.
  defp guarded_open(uri, %{guard_addresses: [_ | _] = addresses} = opts),
    do: open_pinned(uri, addresses, opts)

  defp guarded_open(_uri, %{guard_policy: {:guarded, _}}),
    do: {:error, {:blocked_destination, :unchecked}}

  defp guarded_open(uri, opts), do: do_open(uri, opts)

  # Checked addresses share one deadline.
  defp open_pinned(%URI{port: port} = uri, addresses, opts) do
    deadline = connect_deadline(opts[:connect_timeout])

    opts =
      opts
      |> Map.put(:transport, transport(uri.scheme))
      |> put_server_name(uri)

    addresses
    |> Enum.reduce_while(nil, fn ip, _ ->
      with timeout when timeout != 0 <- time_left(deadline),
           {:ok, conn} <- Gun.open(ip, port, %{opts | connect_timeout: timeout}),
           {:ok, protocol} <- await_up(conn, time_left(deadline)) do
        {:halt, {:ok, conn, protocol, nil}}
      else
        0 -> {:halt, {:error, :timeout}}
        error -> {:cont, error}
      end
    end)
    |> case do
      {:ok, _conn, _protocol, _tunnel} = ok ->
        ok

      error ->
        Logger.warning(
          "Opening connection to #{compose_uri_log(uri)} failed with error #{inspect(error)}"
        )

        error
    end
  end

  defp connect_deadline(:infinity), do: :infinity
  defp connect_deadline(timeout), do: System.monotonic_time(:millisecond) + timeout

  defp time_left(:infinity), do: :infinity
  defp time_left(deadline), do: max(deadline - System.monotonic_time(:millisecond), 0)

  # Connected by address, TLS still names (SNI) and verifies the host. OTP's ssl checks the
  # certificate against server_name_indication when it is set (ssl docs, server_name_indication).
  defp put_server_name(opts, %URI{scheme: "https", host: host}) do
    Map.update!(opts, :tls_opts, &Keyword.put(&1, :server_name_indication, to_charlist(host)))
  end

  defp put_server_name(opts, _uri), do: opts

  defp maybe_add_tls_opts(opts, %URI{scheme: "http"}), do: opts

  defp maybe_add_tls_opts(opts, %URI{scheme: "https"}) do
    tls_opts = [
      verify: :verify_peer,
      cacertfile: CAStore.file_path(),
      depth: 20,
      reuse_sessions: false,
      log_level: :warning,
      customize_hostname_check: [match_fun: :public_key.pkix_verify_hostname_match_fun(:https)]
    ]

    tls_opts =
      if Keyword.keyword?(opts[:tls_opts]) do
        Keyword.merge(tls_opts, opts[:tls_opts])
      else
        tls_opts
      end

    Map.put(opts, :tls_opts, tls_opts)
  end

  defp do_open(%URI{scheme: "http"} = uri, %{proxy: {proxy_host, proxy_port}} = opts) do
    with open_opts <- opts |> proxy_open_opts() |> Map.put(:protocols, [:http]),
         {:ok, conn} <- Gun.open(proxy_host, proxy_port, open_opts),
         {:ok, protocol} <- await_up(conn, opts[:connect_timeout]) do
      {:ok, conn, protocol, :forward_proxy}
    else
      error ->
        Logger.warning(
          "Opening forward proxy connection to #{compose_uri_log(uri)} failed with error #{inspect(error)}"
        )

        error
    end
  end

  defp do_open(uri, %{proxy: {proxy_host, proxy_port}} = opts) do
    connect_opts =
      uri
      |> tunnel_destination(opts)
      |> Map.update!(:host, &connect_host/1)
      |> add_proxy_auth(opts)

    with open_opts <- proxy_open_opts(opts),
         {:ok, conn} <- Gun.open(proxy_host, proxy_port, open_opts),
         {:ok, _proxy_protocol} <- await_up(conn, opts[:connect_timeout]) do
      conn
      |> Gun.connect(connect_opts)
      |> await_proxy_connect(conn, opts[:connect_timeout])
    else
      error ->
        Logger.warning(
          "Opening proxied connection to #{compose_uri_log(uri)} failed with error #{inspect(error)}"
        )

        error
    end
  end

  defp do_open(_uri, %{proxy: {:socks4, _proxy_host, _proxy_port}}) do
    {:error, :socks4_unsupported}
  end

  defp do_open(uri, %{proxy: {proxy_type, proxy_host, proxy_port}} = opts)
       when proxy_type in [:socks, :socks5] do
    socks_opts =
      uri
      |> tunnel_destination(opts)
      |> Map.put(:version, 5)
      |> add_socks_proxy_auth(opts)

    open_opts =
      opts
      |> proxy_open_opts()
      |> Map.put(:protocols, [:socks])
      |> Map.put(:socks_opts, socks_opts)

    with {:ok, conn} <- Gun.open(proxy_host, proxy_port, open_opts),
         {:ok, :socks} <- await_up(conn, opts[:connect_timeout]),
         {:ok, protocol} <- await_tunnel_up(conn, :undefined, opts[:connect_timeout]) do
      {:ok, conn, protocol, nil}
    else
      error ->
        Logger.warning(
          "Opening socks proxied connection to #{compose_uri_log(uri)} failed with error #{inspect(error)}"
        )

        error
    end
  end

  defp do_open(%URI{host: host, port: port} = uri, opts) do
    host = Pleroma.HTTP.AdapterHelper.parse_host(host)
    opts = Map.put(opts, :transport, transport(uri.scheme))

    with {:ok, conn, protocol} <- open_direct(host, port, opts) do
      {:ok, conn, protocol, nil}
    else
      error ->
        Logger.warning(
          "Opening connection to #{compose_uri_log(uri)} failed with error #{inspect(error)}"
        )

        error
    end
  end

  defp open_direct(host, port, opts) do
    result =
      with {:ok, conn} <- Gun.open(host, port, opts),
           {:ok, protocol} <- await_up(conn, opts[:connect_timeout]) do
        {:ok, conn, protocol}
      end

    case inet6_fallback(result, host, opts) do
      {:ok, inet6_opts} -> open_direct(host, port, inet6_opts)
      :error -> result
    end
  end

  # Gun's default when :tcp_opts is not set.
  @default_tcp_opts [send_timeout: 15_000, send_timeout_close: true]

  @doc """
  Gun resolves hostnames with `inet_tcp` (A records only) unless `:inet6` is
  in `:tcp_opts`, for both the :tcp and :tls transports. When the A lookup
  finds nothing, returns the options for one more attempt over IPv6.
  """
  @spec inet6_fallback(term(), Pleroma.HTTP.AdapterHelper.host(), map()) :: {:ok, map()} | :error
  def inet6_fallback({:error, {:down, {:shutdown, :nxdomain}}}, host, opts) when is_list(host) do
    tcp_opts = Map.get(opts, :tcp_opts, @default_tcp_opts)

    if :inet6 in tcp_opts do
      :error
    else
      {:ok, Map.put(opts, :tcp_opts, [:inet6 | tcp_opts])}
    end
  end

  def inet6_fallback(_result, _host, _opts), do: :error

  defp tunnel_destination(uri, opts) do
    opts =
      if match?({:guarded, _}, opts[:guard_policy]), do: put_server_name(opts, uri), else: opts

    host = Pleroma.HTTP.AdapterHelper.parse_host(uri.host)
    add_http2_opts(%{host: host, port: uri.port}, uri.scheme, Map.get(opts, :tls_opts, []))
  end

  # Gun appends the CONNECT port without adding IPv6 brackets.
  defp connect_host({_, _, _, _, _, _, _, _} = ip), do: ~c"[" ++ :inet.ntoa(ip) ++ ~c"]"
  defp connect_host(host), do: host

  defp add_http2_opts(opts, "https", tls_opts) do
    Map.merge(opts, %{protocols: [:http2, :http], transport: :tls, tls_opts: tls_opts})
  end

  defp add_http2_opts(opts, _, _), do: opts

  defp add_proxy_auth(connect_opts, %{proxy_auth: {username, password}})
       when is_binary(username) and is_binary(password) do
    Map.merge(connect_opts, %{username: username, password: password})
  end

  defp add_proxy_auth(connect_opts, _), do: connect_opts

  defp add_socks_proxy_auth(socks_opts, %{proxy_auth: {username, password}})
       when is_binary(username) and is_binary(password) do
    Map.put(socks_opts, :auth, [{:username_password, username, password}])
  end

  defp add_socks_proxy_auth(socks_opts, _), do: socks_opts

  defp proxy_open_opts(opts) do
    proxy_tls_opts = Map.get(opts, :proxy_tls_opts, [])

    opts =
      opts
      |> Map.drop([:proxy, :proxy_auth, :proxy_tls_opts, :tls_opts])
      |> Map.put_new(:transport, :tcp)

    if opts.transport == :tls do
      Map.put(opts, :tls_opts, proxy_tls_opts)
    else
      opts
    end
  end

  defp await_up(conn, timeout) do
    case Gun.await_up(conn, timeout) do
      {:ok, protocol} ->
        {:ok, protocol}

      error ->
        Gun.close(conn)
        error
    end
  end

  defp await_proxy_connect(stream, conn, timeout) do
    case Gun.await(conn, stream) do
      {:response, :fin, 200, _headers} ->
        case await_tunnel_up(conn, stream, timeout) do
          {:ok, protocol} -> {:ok, conn, protocol, stream}
          error -> error
        end

      {:response, _fin, 407, _headers} ->
        close_with_error(conn, :proxy_auth_failed)

      {:response, _fin, status, _headers} when is_integer(status) ->
        close_with_error(conn, {:proxy_connect_failed, status})

      error ->
        Gun.close(conn)
        error
    end
  end

  defp close_with_error(conn, reason) do
    Gun.close(conn)
    {:error, reason}
  end

  defp transport("https"), do: :tls
  defp transport(_), do: :tcp

  defp await_tunnel_up(conn, stream_ref, timeout) do
    case Gun.await_tunnel_up(conn, stream_ref, timeout) do
      {:ok, protocol} ->
        {:ok, protocol}

      error ->
        Gun.close(conn)
        error
    end
  end

  def compose_uri_log(%URI{scheme: scheme, host: host, path: path}) do
    "#{scheme}://#{host}#{path}"
  end
end
