# Pleroma: A lightweight social networking server
# Copyright © 2017-2022 Pleroma Authors <https://pleroma.social/>
# SPDX-License-Identifier: AGPL-3.0-only

defmodule Pleroma.Tests.RawProxy do
  @moduledoc """
  Loopback CONNECT and SOCKS5 proxies on top of `Pleroma.Tests.RawServer`, for
  tests that run a real adapter through a proxy.

  Options for both:

    * `notify: pid` sends `{:connect_proxy, proxy_authorization, host, port}` or
      `{:socks5_proxy, username, password, host, port}` for each tunnel
    * `hosts: %{"name" => "127.0.0.1"}` connects to the given address instead
      of resolving the name
  """

  alias Pleroma.Tests.RawServer

  @timeout 2_000
  @idle_timeout 10_000

  @doc """
  Starts an HTTP CONNECT proxy. With `require_auth: true` a CONNECT without
  Proxy-Authorization gets a 407, as does any CONNECT the proxy cannot open.
  """
  def start_connect(opts \\ []) do
    RawServer.start(&serve_connect(&1, opts))
  end

  defp serve_connect(conn, opts) do
    with {:ok, %{method: "CONNECT", target: authority} = request} <- RawServer.recv_request(conn),
         auth = RawServer.header(request, "proxy-authorization"),
         true <- auth != nil or !opts[:require_auth],
         {:ok, host, port} <- parse_authority(authority),
         {:ok, upstream} <- connect_upstream(host, port, opts[:hosts]) do
      notify(opts, {:connect_proxy, auth, host, port})
      :ok = :gen_tcp.send(conn.socket, "HTTP/1.1 200 Connection established\r\n\r\n")
      tunnel(conn.socket, upstream, request.rest)
    else
      _ ->
        :gen_tcp.send(
          conn.socket,
          "HTTP/1.1 407 Proxy Authentication Required\r\nContent-Length: 0\r\n\r\n"
        )
    end
  end

  defp parse_authority(authority) do
    with [host, port] <- String.split(authority, ":", parts: 2),
         {port, ""} <- Integer.parse(port) do
      {:ok, host, port}
    else
      _ -> {:error, :invalid_authority}
    end
  end

  @doc "Starts a SOCKS5 proxy that takes no auth or username/password auth."
  def start_socks5(opts \\ []) do
    RawServer.start(&serve_socks5(&1.socket, opts))
  end

  defp serve_socks5(socket, opts) do
    with {:ok, <<5, method_count>>} <- :gen_tcp.recv(socket, 2, @timeout),
         {:ok, methods} <- :gen_tcp.recv(socket, method_count, @timeout),
         {:ok, username, password} <- negotiate_socks5_auth(socket, methods),
         {:ok, host, port} <- recv_socks5_destination(socket),
         {:ok, upstream} <- connect_upstream(host, port, opts[:hosts]),
         :ok <- :gen_tcp.send(socket, <<5, 0, 0, 1, 0, 0, 0, 0, 0, 0>>) do
      notify(opts, {:socks5_proxy, username, password, host, port})
      tunnel(socket, upstream)
    end
  end

  defp negotiate_socks5_auth(socket, methods) do
    cond do
      :binary.match(methods, <<2>>) != :nomatch ->
        with :ok <- :gen_tcp.send(socket, <<5, 2>>),
             {:ok, username, password} <- recv_socks5_auth(socket),
             :ok <- :gen_tcp.send(socket, <<1, 0>>) do
          {:ok, username, password}
        end

      :binary.match(methods, <<0>>) != :nomatch ->
        with :ok <- :gen_tcp.send(socket, <<5, 0>>) do
          {:ok, nil, nil}
        end

      true ->
        {:error, :unsupported_auth}
    end
  end

  defp recv_socks5_auth(socket) do
    with {:ok, <<1, username_length>>} <- :gen_tcp.recv(socket, 2, @timeout),
         {:ok, username} <- :gen_tcp.recv(socket, username_length, @timeout),
         {:ok, <<password_length>>} <- :gen_tcp.recv(socket, 1, @timeout),
         {:ok, password} <- :gen_tcp.recv(socket, password_length, @timeout) do
      {:ok, username, password}
    end
  end

  defp recv_socks5_destination(socket) do
    with {:ok, <<5, 1, 0, address_type>>} <- :gen_tcp.recv(socket, 4, @timeout),
         {:ok, host} <- recv_socks5_host(socket, address_type),
         {:ok, <<port::16>>} <- :gen_tcp.recv(socket, 2, @timeout) do
      {:ok, host, port}
    end
  end

  defp recv_socks5_host(socket, 1) do
    with {:ok, <<a, b, c, d>>} <- :gen_tcp.recv(socket, 4, @timeout) do
      {:ok, Enum.join([a, b, c, d], ".")}
    end
  end

  defp recv_socks5_host(socket, 3) do
    with {:ok, <<length>>} <- :gen_tcp.recv(socket, 1, @timeout) do
      :gen_tcp.recv(socket, length, @timeout)
    end
  end

  @doc "Opens a TCP connection to `host`, or to its entry in `hosts`."
  def connect_upstream(host, port, hosts \\ nil) do
    host = Map.get(hosts || %{}, host, host)

    :gen_tcp.connect(
      String.to_charlist(host),
      port,
      [:binary, active: false, packet: :raw],
      @timeout
    )
  end

  @doc """
  Relays bytes both ways until either side closes or both are idle for 10 s.
  `rest` is sent upstream first: bytes the client sent after the request that
  opened the tunnel. Call it from the process that owns both sockets.
  """
  def tunnel(client, upstream, rest \\ "") do
    if rest != "", do: :ok = :gen_tcp.send(upstream, rest)
    :ok = :inet.setopts(client, active: :once)
    :ok = :inet.setopts(upstream, active: :once)
    tunnel_loop(client, upstream)
    :gen_tcp.close(client)
    :gen_tcp.close(upstream)
  end

  defp tunnel_loop(client, upstream) do
    receive do
      {:tcp, ^client, data} ->
        relay(data, client, upstream, client, upstream)

      {:tcp, ^upstream, data} ->
        relay(data, upstream, client, client, upstream)

      {:tcp_closed, _socket} ->
        :ok

      {:tcp_error, _socket, _reason} ->
        :ok
    after
      @idle_timeout -> :ok
    end
  end

  # A peer that closes mid-relay ends the tunnel instead of crashing it.
  defp relay(data, from, to, client, upstream) do
    with :ok <- :gen_tcp.send(to, data),
         :ok <- :inet.setopts(from, active: :once) do
      tunnel_loop(client, upstream)
    end
  end

  defp notify(opts, message) do
    if pid = opts[:notify], do: send(pid, message)
  end
end
