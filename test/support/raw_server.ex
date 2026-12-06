# Pleroma: A lightweight social networking server
# Copyright © 2017-2022 Pleroma Authors <https://pleroma.social/>
# SPDX-License-Identifier: AGPL-3.0-only

defmodule Pleroma.Tests.RawServer do
  @moduledoc """
  A loopback HTTP/1.1 server on a raw socket, for tests that run a real adapter
  (Hackney, Gun) and need exact control of the bytes on the wire: truncated
  bodies, a close without a response, keep-alive and the like.

  For an ordinary origin, Bandit with a Plug is simpler. For proxies, see
  `Pleroma.Tests.RawProxy`.

  Call `start/2` or `start_http/2` from the test process (`setup` is fine): the
  listener belongs to the test and the acceptor is started with
  `start_supervised!/1`, so both go away when the test ends.

  Each connection gets its own unlinked process, so a handler that crashes on
  purpose does not take the acceptor down. A handler reports to the test by
  sending messages to a pid it closes over.
  """

  import ExUnit.Callbacks, only: [start_supervised!: 1]

  @certfile Path.expand("../fixtures/server.pem", __DIR__)
  @keyfile Path.expand("../fixtures/private_key.pem", __DIR__)
  @timeout 2_000
  @max_head 65_536

  @doc """
  Starts a server that calls `handler.(conn)` once per connection, with the
  socket not yet read from. The socket is closed when the handler returns.

  Options: `tls: true` serves HTTPS with the test certificate; `keep_alive`
  is for `start_http/2`.
  """
  def start(handler, opts \\ []) when is_function(handler, 1) do
    transport = if opts[:tls], do: :ssl, else: :gen_tcp
    keep_alive = Keyword.get(opts, :keep_alive, false)

    {:ok, listener} =
      transport.listen(
        0,
        [:binary, active: false, packet: :raw, reuseaddr: true, ip: {127, 0, 0, 1}] ++
          tls_listen_opts(transport)
      )

    {:ok, {_ip, port}} = sockname(transport, listener)

    start_supervised!(%{
      id: {__MODULE__, port},
      restart: :temporary,
      start:
        {Task, :start_link, [fn -> accept_loop(transport, listener, handler, keep_alive) end]}
    })

    scheme = if transport == :ssl, do: "https", else: "http"
    %{port: port, base_url: "#{scheme}://127.0.0.1:#{port}"}
  end

  @doc """
  Starts a server that reads each request and calls `handler.(conn, request)`.

  With `keep_alive: true` it reads the next request from the same connection
  after the handler returns, and `respond/4` says `Connection: keep-alive`.
  Otherwise the connection is closed after one request. Also takes `tls: true`.
  """
  def start_http(handler, opts \\ []) when is_function(handler, 2) do
    start(&serve_requests(&1, handler), opts)
  end

  defp serve_requests(conn, handler) do
    with {:ok, request} <- recv_request(conn) do
      handler.(conn, request)
      if conn.keep_alive, do: serve_requests(conn, handler)
    end
  end

  @doc """
  Reads a request head. Returns `{:ok, request}` with `method`, `target` (the
  path, or the authority of a CONNECT), `head` (the raw request line and
  headers, ending in a blank line) and `rest` (bytes read after the head).
  """
  def recv_request(conn, acc \\ <<>>) do
    case :binary.match(acc, "\r\n\r\n") do
      {index, 4} ->
        <<head::binary-size(index + 4), rest::binary>> = acc

        case head |> String.split("\r\n", parts: 2) |> hd() |> String.split(" ") do
          [method, target, _protocol] ->
            {:ok, %{method: method, target: target, head: head, rest: rest}}

          _ ->
            {:error, :invalid_request}
        end

      :nomatch when byte_size(acc) > @max_head ->
        {:error, :too_large}

      :nomatch ->
        with {:ok, data} <- conn.transport.recv(conn.socket, 0, @timeout) do
          recv_request(conn, acc <> data)
        end
    end
  end

  @doc "The value of a request header (case-insensitive name), or nil."
  def header(%{head: head}, name), do: header(head, name)

  def header(head, name) when is_binary(head) do
    name = String.downcase(name)

    head
    |> String.split("\r\n")
    |> Enum.find_value(fn line ->
      case String.split(line, ":", parts: 2) do
        [key, value] -> if String.downcase(key) == name, do: String.trim(value)
        _ -> nil
      end
    end)
  end

  @doc "Reads a request body framed by Content-Length or chunked encoding."
  def recv_body(conn, request) do
    cond do
      header(request, "transfer-encoding") == "chunked" ->
        recv_chunked(conn, request.rest, "")

      length = header(request, "content-length") ->
        with {:ok, body, _rest} <- take(conn, request.rest, String.to_integer(length)) do
          {:ok, body}
        end

      true ->
        {:ok, request.rest}
    end
  end

  defp recv_chunked(conn, buffer, acc) do
    with {:ok, line, buffer} <- take_line(conn, buffer),
         {size, ""} <- Integer.parse(line, 16) do
      if size == 0 do
        {:ok, acc}
      else
        with {:ok, <<chunk::binary-size(size), "\r\n">>, buffer} <- take(conn, buffer, size + 2) do
          recv_chunked(conn, buffer, acc <> chunk)
        end
      end
    end
  end

  defp take_line(conn, buffer) do
    case :binary.match(buffer, "\r\n") do
      {index, 2} ->
        <<line::binary-size(index), "\r\n", rest::binary>> = buffer
        {:ok, line, rest}

      :nomatch ->
        with {:ok, data} <- conn.transport.recv(conn.socket, 0, @timeout) do
          take_line(conn, buffer <> data)
        end
    end
  end

  defp take(_conn, buffer, size) when byte_size(buffer) >= size do
    <<bytes::binary-size(size), rest::binary>> = buffer
    {:ok, bytes, rest}
  end

  defp take(conn, buffer, size) do
    with {:ok, data} <- conn.transport.recv(conn.socket, 0, @timeout) do
      take(conn, buffer <> data, size)
    end
  end

  @doc """
  Sends a response with Content-Length and a Connection header that matches
  the server's keep-alive setting, then `headers`.
  """
  def respond(conn, status, headers \\ [], body \\ "") do
    headers =
      [
        {"Content-Length", Integer.to_string(byte_size(body))},
        {"Connection", connection(conn)}
      ] ++ headers

    send_raw(conn, [status_line(status), encode_headers(headers), "\r\n", body])
  end

  @doc "Sends a 200 response in chunked encoding, one chunk per element of `chunks`."
  def respond_chunked(conn, chunks, headers \\ []) do
    headers = [{"Transfer-Encoding", "chunked"}, {"Connection", connection(conn)}] ++ headers

    send_raw(conn, [
      status_line(200),
      encode_headers(headers),
      "\r\n",
      Enum.map(chunks, &[Integer.to_string(byte_size(&1), 16), "\r\n", &1, "\r\n"]),
      "0\r\n\r\n"
    ])
  end

  @doc "Sends bytes as they are."
  def send_raw(conn, iodata), do: conn.transport.send(conn.socket, iodata)

  @doc "Hackney `ssl_options` that accept the test certificate."
  def tls_client_opts do
    [
      server_name_indication: ~c"localhost",
      verify_fun: {fn _, _, state -> {:valid, state} end, []}
    ]
  end

  defp connection(%{keep_alive: true}), do: "keep-alive"
  defp connection(_conn), do: "close"

  defp status_line(status) do
    ["HTTP/1.1 ", Integer.to_string(status), " ", Plug.Conn.Status.reason_phrase(status), "\r\n"]
  end

  defp encode_headers(headers) do
    Enum.map(headers, fn {key, value} -> [key, ": ", value, "\r\n"] end)
  end

  defp accept_loop(transport, listener, handler, keep_alive) do
    with {:ok, socket} <- accept(transport, listener) do
      conn = %{transport: transport, socket: socket, keep_alive: keep_alive}
      pid = spawn(fn -> receive(do: (:serve -> serve(conn, handler))) end)
      :ok = transport.controlling_process(socket, pid)
      send(pid, :serve)
      accept_loop(transport, listener, handler, keep_alive)
    end
  end

  # A failed TLS handshake drops that connection, not the server.
  defp accept(:ssl, listener) do
    with {:ok, socket} <- :ssl.transport_accept(listener) do
      case :ssl.handshake(socket, @timeout) do
        {:ok, socket} -> {:ok, socket}
        {:error, _} -> accept(:ssl, listener)
      end
    end
  end

  defp accept(:gen_tcp, listener), do: :gen_tcp.accept(listener)

  defp serve(conn, handler) do
    handler.(conn)
  after
    conn.transport.close(conn.socket)
  end

  defp sockname(:ssl, socket), do: :ssl.sockname(socket)
  defp sockname(:gen_tcp, socket), do: :inet.sockname(socket)

  defp tls_listen_opts(:ssl), do: [certfile: @certfile, keyfile: @keyfile]
  defp tls_listen_opts(:gen_tcp), do: []
end
