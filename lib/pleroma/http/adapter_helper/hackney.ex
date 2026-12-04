# Pleroma: A lightweight social networking server
# Copyright © 2017-2022 Pleroma Authors <https://pleroma.social/>
# SPDX-License-Identifier: AGPL-3.0-only

defmodule Pleroma.HTTP.AdapterHelper.Hackney do
  @behaviour Pleroma.HTTP.AdapterHelper

  alias Pleroma.HTTP.Guard

  @defaults [
    follow_redirect: false,
    force_redirect: false,
    with_body: true
  ]

  @spec options(keyword(), URI.t()) :: keyword()
  def options(connection_opts \\ [], %URI{} = uri) do
    proxy = Pleroma.Config.get([:http, :proxy_url])

    config_opts = Pleroma.Config.get([:http, :adapter], [])

    url_encoding =
      Keyword.new()
      |> Keyword.put(:path_encode_fun, fn path -> path end)

    @defaults
    |> Keyword.merge(url_encoding)
    |> Keyword.merge(config_opts)
    |> Keyword.merge(connection_opts)
    |> add_scheme_opts(uri)
    |> maybe_add_with_body()
    |> Pleroma.HTTP.AdapterHelper.maybe_add_proxy(proxy)
    |> Keyword.put(:follow_redirect, false)
    |> Keyword.put(:force_redirect, false)
    |> normalize_proxy()
    |> Pleroma.HTTP.TLS.put_hackney_ssl_options()
  end

  @doc false
  def check_destination(url, opts) do
    case proxy_type(opts[:proxy]) do
      nil ->
        Guard.check_url(url)

      :socks5 ->
        if socks_resolution(opts) == :local,
          do: Guard.check_url(url),
          else: Guard.check_proxied(url)

      _ ->
        Guard.check_proxied(url)
    end
  end

  defp socks_resolution(opts) do
    case Keyword.get(opts, :socks5_resolve, :undefined) do
      :undefined -> :proplists.get_value(:socks5_resolve, opts[:connect_options] || [], :remote)
      mode -> mode
    end
  end

  # Only explicit proxy options qualify. Hackney can bypass environment proxies via NO_PROXY.
  defp proxy_type({host, port})
       when (is_list(host) or is_binary(host) or is_atom(host)) and port in 1..65_535,
       do: :http

  defp proxy_type({type, host, port})
       when type in [:connect, :socks5] and
              (is_list(host) or is_binary(host) or is_atom(host)) and port in 1..65_535,
       do: type

  defp proxy_type(proxy) when is_binary(proxy) or is_list(proxy) do
    case :hackney.parse_proxy_url(proxy) do
      {:ok, %{scheme: scheme, host: [_ | _], port: port}} when port in 1..65_535 -> scheme
      _ -> nil
    end
  end

  defp proxy_type(_), do: nil

  # Hackney 4 ignores a proxy whose host is an IP tuple and connects directly.
  # ConfigDB turns a numeric proxy host into such a tuple.
  defp normalize_proxy(opts) do
    case Keyword.fetch(opts, :proxy) do
      {:ok, {type, host, port}} when is_tuple(host) ->
        Keyword.put(opts, :proxy, {type, :inet.ntoa(host), port})

      {:ok, {host, port}} when is_tuple(host) ->
        Keyword.put(opts, :proxy, {:inet.ntoa(host), port})

      _ ->
        opts
    end
  end

  defp add_scheme_opts(opts, _), do: opts

  defp maybe_add_with_body(opts) do
    if opts[:max_body] do
      Keyword.put(opts, :with_body, true)
    else
      opts
    end
  end
end
