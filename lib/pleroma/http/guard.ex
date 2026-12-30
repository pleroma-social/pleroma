# Pleroma: A lightweight social networking server
# Copyright © 2017-2022 Pleroma Authors <https://pleroma.social/>
# SPDX-License-Identifier: AGPL-3.0-only

defmodule Pleroma.HTTP.Guard do
  @moduledoc """
  Refuses outbound fetches to addresses that are not on the public
  internet, so a link, an attachment, an inbox or a profile field cannot make the server read its
  own network (loopback services, the LAN, cloud metadata).

  `Pleroma.HTTP` applies it to every request and redirect hop. Both DNS families are checked,
  and every answer must pass. Gun pins direct connections to checked addresses. Forward proxies
  and CONNECT or SOCKS5 tunnels receive the URL host after a fresh check. The proxy resolves the
  host itself and is responsible for DNS rebinding between the local check and its lookup.
  Guarded pool checkout keys on the policy fingerprint and checks the destination every time.

  The guard decodes hostname escapes and uses IDNA ASCII names without a final root dot for
  lookups and origin comparisons. The HTTP client receives the original URL hostname.
  Proxied hostnames are looked up locally and any answers must pass the address check.
  When the local lookup finds no addresses, subdomains of `proxy_resolved_suffixes` (default
  `[".onion", ".i2p"]`) may resolve at the proxy. Suffixes match whole labels, ignoring case
  and a final dot.

  Refused: 0/8, 10/8, 100.64/10 (CGNAT, Alibaba metadata), 127/8, 169.254/16 (link-local, cloud
  metadata), 172.16/12, 192.0.0/24, 192.0.2/24, 192.88.99/24, 192.168/16, 198.18/15,
  198.51.100/24, 203.0.113/24, 224/4 (multicast), 240/4 (reserved, broadcast); IPv6 ::/96 (which
  holds :: and ::1), ::ffff:0:0:0/96, 64:ff9b:1::/48, 100::/64, 2001::/23 (Teredo, ORCHID),
  2001:db8::/32 and 3fff::/20 (documentation), 5f00::/16 (SRv6 SIDs), fc00::/7 (ULA, AWS
  fd00:ec2::254), fe80::/10, fec0::/10, ff00::/8. An IPv6 address that carries an IPv4 address
  (IPv4-mapped ::ffff:a.b.c.d, NAT64 64:ff9b::/96, 6to4 2002::/16) is judged by that IPv4 address.

  Exceptions for the instance's own endpoints:

    * `allow_private: true` in a `Pleroma.HTTP` call: the URL is built from admin config
      (Meilisearch, translation, IPFS, webhooks). Never for a URL a user or a
      remote server supplied.
    * `config :pleroma, Pleroma.HTTP.Guard, allow: [...]`: HTTP or HTTPS origins such as
      `"http://127.0.0.1:8080"` or `"https://search.internal"`. Any address passes for the
      exact scheme, host and port. Direct Gun connections still resolve and pin.
    * The configured Endpoint, media proxy, upload and media preview proxy origins, and the S3
      public endpoint while S3 is the uploader, allow any address for their exact scheme, host and
      port. Direct Gun connections still resolve and pin.
  """

  import Bitwise

  require Logger

  @type reason :: :private_address | :invalid_url
  @type error :: {:error, {:blocked_destination, reason()}} | {:error, term()}

  @blocked_v4 [
    {{0, 0, 0, 0}, 8},
    {{10, 0, 0, 0}, 8},
    {{100, 64, 0, 0}, 10},
    {{127, 0, 0, 0}, 8},
    {{169, 254, 0, 0}, 16},
    {{172, 16, 0, 0}, 12},
    {{192, 0, 0, 0}, 24},
    {{192, 0, 2, 0}, 24},
    {{192, 88, 99, 0}, 24},
    {{192, 168, 0, 0}, 16},
    {{198, 18, 0, 0}, 15},
    {{198, 51, 100, 0}, 24},
    {{203, 0, 113, 0}, 24},
    {{224, 0, 0, 0}, 4},
    {{240, 0, 0, 0}, 4}
  ]

  @blocked_v6 [
    {{0, 0, 0, 0, 0, 0, 0, 0}, 96},
    {{0, 0, 0, 0, 0xFFFF, 0, 0, 0}, 96},
    {{0x64, 0xFF9B, 1, 0, 0, 0, 0, 0}, 48},
    {{0x100, 0, 0, 0, 0, 0, 0, 0}, 64},
    {{0x2001, 0, 0, 0, 0, 0, 0, 0}, 23},
    {{0x2001, 0xDB8, 0, 0, 0, 0, 0, 0}, 32},
    {{0x3FFF, 0, 0, 0, 0, 0, 0, 0}, 20},
    {{0x5F00, 0, 0, 0, 0, 0, 0, 0}, 16},
    {{0xFC00, 0, 0, 0, 0, 0, 0, 0}, 7},
    {{0xFE80, 0, 0, 0, 0, 0, 0, 0}, 10},
    {{0xFEC0, 0, 0, 0, 0, 0, 0, 0}, 10},
    {{0xFF00, 0, 0, 0, 0, 0, 0, 0}, 8}
  ]

  @doc """
  Whether a URL may be fetched: `:ok`, `{:error, {:blocked_destination, reason}}`, or the lookup
  error (`{:error, :nxdomain}`). Resolves the host. A pre-check only: the fetch checks again.
  """
  @spec check_url(String.t() | URI.t()) :: :ok | error()
  def check_url(url) do
    with {:ok, uri} <- parse_url(url),
         {:ok, _addresses} <- addresses(uri, policy(), false) do
      :ok
    end
  end

  @doc """
  The addresses a connection to `uri` may use, IPv4 first, every one of them checked. An
  allowed origin resolves without filtering its answers. The connection must be pinned to
  them: when one DNS family times out, the other family's answers are returned.
  """
  @spec addresses(URI.t()) :: {:ok, [:inet.ip_address(), ...]} | error()
  def addresses(uri), do: addresses(uri, policy())

  @doc false
  def addresses(%URI{} = uri, policy), do: addresses(uri, policy, true)

  defp addresses(uri, {origins, _suffixes}, pinned?) do
    with {:ok, %{host: host} = uri} <- normalized_uri(uri) do
      allowed? = origin(uri) in origins

      case :inet.parse_strict_address(to_charlist(host)) do
        {:ok, ip} ->
          check_addresses(host, [ip], allowed?)

        {:error, _} ->
          resolve_and_check(host, allowed?, pinned?)
      end
    end
  end

  @doc """
  Checks a proxied destination locally. Matching suffixes may resolve at the proxy if no
  local addresses are found.
  """
  @spec check_proxied(URI.t() | String.t()) :: :ok | error()
  def check_proxied(url) do
    with {:ok, _} <- proxied_addresses(url, policy()), do: :ok
  end

  @doc false
  def proxied_addresses(url, {origins, suffixes}) do
    with {:ok, %{host: host} = uri} <- normalized_uri(url) do
      allowed? = origin(uri) in origins

      case :inet.parse_address(to_charlist(host)) do
        {:ok, ip} ->
          check_addresses(host, [ip], allowed?)

        {:error, _} ->
          case resolve_and_check(host, allowed?, false) do
            {:error, :nxdomain} = error ->
              if proxy_resolved?(host, suffixes), do: {:ok, :proxy_resolved}, else: error

            checked ->
              checked
          end
      end
    end
  end

  defp proxy_resolved?(host, suffixes) do
    valid_hostname?(host) and
      Enum.any?(suffixes, fn suffix ->
        String.ends_with?(host, "." <> suffix)
      end)
  end

  @doc "Whether an address is outside the public internet (see the module doc for the ranges)."
  @spec blocked_address?(:inet.ip_address()) :: boolean()
  def blocked_address?({_, _, _, _} = ip), do: Enum.any?(@blocked_v4, &in_cidr?(ip, &1))

  def blocked_address?({_, _, _, _, _, _, _, _} = ip) do
    case embedded_v4(ip) do
      {:ok, v4} -> blocked_address?(v4)
      :none -> Enum.any?(@blocked_v6, &in_cidr?(ip, &1))
    end
  end

  defp embedded_v4({0, 0, 0, 0, 0, 0xFFFF, g, h}), do: {:ok, v4(g, h)}
  defp embedded_v4({0x64, 0xFF9B, 0, 0, 0, 0, g, h}), do: {:ok, v4(g, h)}
  defp embedded_v4({0x2002, b, c, _, _, _, _, _}), do: {:ok, v4(b, c)}
  defp embedded_v4(_), do: :none

  defp v4(hi, lo), do: {hi >>> 8, hi &&& 0xFF, lo >>> 8, lo &&& 0xFF}

  @doc false
  def parse_url(%URI{scheme: scheme, host: host} = uri)
      when scheme in ["http", "https"] and is_binary(host) and host != "",
      do: {:ok, uri}

  def parse_url(url) when is_binary(url), do: url |> URI.parse() |> parse_url()
  def parse_url(_), do: {:error, {:blocked_destination, :invalid_url}}

  defp normalized_uri(url) do
    with {:ok, uri} <- parse_url(url),
         {:ok, ascii} <- uri.host |> decode_host() |> ascii_host(),
         host when host != "" <- ascii |> String.downcase() |> String.replace_suffix(".", "") do
      {:ok, %{uri | host: host}}
    else
      _ -> {:error, {:blocked_destination, :invalid_url}}
    end
  end

  # A percent-escaped host is refused, not decoded: some clients resolve the escaped name as
  # written and others decode it, so the checked name could differ from the resolved one.
  defp decode_host(host) do
    host = host |> String.trim_leading("[") |> String.trim_trailing("]")
    if String.contains?(host, "%"), do: :error, else: host
  end

  defp ascii_host(:error), do: :error

  defp ascii_host(host) do
    case :unicode.characters_to_list(host) do
      chars when is_list(chars) and length(chars) == byte_size(host) ->
        {:ok, host}

      chars when is_list(chars) ->
        {:ok, chars |> :string.lowercase() |> :idna.encode() |> List.to_string()}

      _ ->
        :error
    end
  catch
    :exit, _ -> :error
  end

  @doc false
  def policy do
    {Enum.sort(Enum.uniq(allowlist() ++ own_origins())), proxy_resolved_suffixes()}
  end

  defp proxy_resolved_suffixes do
    [__MODULE__, :proxy_resolved_suffixes]
    |> Pleroma.Config.get([])
    |> List.wrap()
    |> Enum.filter(&is_binary/1)
    |> Enum.filter(&String.valid?/1)
    |> Enum.map(fn suffix ->
      suffix |> String.trim_leading(".") |> String.trim_trailing(".") |> String.downcase()
    end)
    |> Enum.filter(&valid_hostname?/1)
    |> Enum.uniq()
    |> Enum.sort()
  end

  @doc """
  The policy for a request exempted with `allow_private: true`: it covers the exempted URL's
  origin only, so a redirect to another origin is checked like any other request.
  """
  @spec exempt(URI.t()) :: {:exempt, tuple()} | {:exempt_url, String.t()}
  def exempt(%URI{} = uri) do
    case normalized_uri(uri) do
      {:ok, normalized} -> {:exempt, origin(normalized)}
      _ -> exempt_url(URI.to_string(uri))
    end
  end

  @doc """
  The exemption for an `allow_private: true` URL that is not an http(s) URL with a host (an adapter
  may still accept it): it covers that exact URL, and any redirect from it is checked.
  """
  @spec exempt_url(String.t()) :: {:exempt_url, String.t()}
  def exempt_url(url) when is_binary(url), do: {:exempt_url, url}

  @doc """
  The policy one request or redirect hop runs under. An exempt policy stays exempt (`false`) on
  its own origin and is guarded anywhere else.
  """
  @spec hop_policy(term(), URI.t() | String.t()) :: term()
  def hop_policy({:exempt, exempt_origin}, url) do
    case normalized_uri(url) do
      {:ok, uri} ->
        if origin(uri) == exempt_origin, do: false, else: {:guarded, policy_fingerprint()}

      _ ->
        {:guarded, policy_fingerprint()}
    end
  end

  # Middleware may re-encode the URL, so it is compared without its query and with its path
  # decoded.
  def hop_policy({:exempt_url, exempt_url}, url) do
    if same_location?(exempt_url, url), do: false, else: {:guarded, policy_fingerprint()}
  end

  def hop_policy(policy, _url), do: policy

  defp same_location?(a, b) when is_binary(a) and is_binary(b) do
    location = fn url ->
      uri = URI.parse(url)
      {uri.scheme, uri.host, uri.port, uri.path && URI.decode(uri.path)}
    end

    location.(a) == location.(b)
  end

  defp same_location?(_a, _b), do: false

  @doc "A fingerprint of the current destination policy for guarded pool reuse."
  def policy_fingerprint, do: policy_fingerprint(policy())

  @doc false
  def policy_fingerprint(policy), do: :crypto.hash(:sha256, :erlang.term_to_binary(policy))

  defp own_origins do
    [
      endpoint_url(),
      Pleroma.Config.get([:media_proxy, :base_url]),
      Pleroma.Config.get([Pleroma.Upload, :base_url]),
      s3_public_endpoint(),
      Pleroma.Config.get([:media_preview_proxy, :base_url])
    ]
    |> Enum.flat_map(fn url ->
      case normalized_uri(url) do
        {:ok, uri} -> [origin(uri)]
        _ -> []
      end
    end)
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp s3_public_endpoint do
    if Pleroma.Config.get([Pleroma.Upload, :uploader]) == Pleroma.Uploaders.S3,
      do: Pleroma.Config.get([Pleroma.Uploaders.S3, :public_endpoint])
  end

  defp endpoint_url do
    if Process.whereis(Pleroma.Web.Endpoint), do: Pleroma.Web.Endpoint.url()
  end

  defp origin(uri),
    do: {uri.scheme, uri.host, uri.port || URI.default_port(uri.scheme)}

  # A client that resolves the name again could get the family that did not answer here, so
  # only a connection pinned to the checked addresses accepts a partial answer.
  defp resolve_and_check(host, allowed?, pinned?) do
    case resolver().getaddrs(to_charlist(host)) do
      {:ok, [_ | _] = ips} ->
        check_addresses(host, Enum.sort_by(ips, &tuple_size/1), allowed?)

      {:partial, ips, _reason} when pinned? ->
        check_addresses(host, Enum.sort_by(ips, &tuple_size/1), allowed?)

      {:partial, _ips, reason} ->
        {:error, reason}

      {:ok, []} ->
        {:error, :nxdomain}

      {:error, _} = error ->
        error
    end
  end

  defp check_addresses(_host, ips, true), do: {:ok, ips}

  defp check_addresses(host, ips, false) do
    case Enum.find(ips, &blocked_address?/1) do
      nil -> {:ok, ips}
      blocked -> refuse(host, blocked)
    end
  end

  defp in_cidr?(ip, {net, bits}) when tuple_size(ip) == tuple_size(net) do
    <<a::bitstring-size(^bits), _::bitstring>> = to_bits(ip)
    <<b::bitstring-size(^bits), _::bitstring>> = to_bits(net)
    a == b
  end

  defp in_cidr?(_ip, _cidr), do: false

  defp to_bits({a, b, c, d}), do: <<a, b, c, d>>

  defp to_bits({a, b, c, d, e, f, g, h}),
    do: <<a::16, b::16, c::16, d::16, e::16, f::16, g::16, h::16>>

  # Read on every check, so a ConfigDB change applies at once.
  defp allowlist do
    [__MODULE__, :allow]
    |> Pleroma.Config.get([])
    |> List.wrap()
    |> Enum.flat_map(&allow_entry/1)
  end

  defp allow_entry(entry) when is_binary(entry) do
    with true <- String.valid?(entry) and String.trim(entry) == entry,
         %URI{path: nil, query: nil, fragment: nil, userinfo: nil} = raw_uri <- URI.parse(entry),
         {:ok, uri} <- normalized_uri(raw_uri),
         true <- uri.port in 1..65_535,
         true <- valid_origin_authority?(raw_uri) and valid_origin_host?(uri) do
      [origin(uri)]
    else
      _ -> skip_entry(entry)
    end
  end

  defp allow_entry(entry), do: skip_entry(entry)

  # URI.parse/1 can drop malformed ports and trailing authority text.
  defp valid_origin_authority?(%URI{authority: "[" <> _ = authority, host: host}) do
    match?({:ok, _}, :inet.parse_ipv6strict_address(to_charlist(host))) and
      valid_origin_authority?(authority, "[" <> host <> "]")
  end

  defp valid_origin_authority?(%URI{authority: authority, host: host}),
    do: valid_origin_authority?(authority, host)

  defp valid_origin_authority?(authority, host) do
    size = byte_size(host)

    case authority do
      ^host -> true
      <<^host::binary-size(^size), ?:, port::binary>> -> Regex.match?(~r/\A[0-9]+\z/, port)
      _ -> false
    end
  end

  # Bracketed IPv6 is checked when validating the authority.
  defp valid_origin_host?(%URI{authority: "[" <> _}), do: true

  defp valid_origin_host?(%URI{host: host}) do
    valid_hostname?(host, true) and Enum.all?(String.split(host, "."), &valid_origin_label?/1)
  end

  defp valid_origin_label?(label) when byte_size(label) in 1..63 do
    case label do
      "xn--" <> _ ->
        chars = to_charlist(label)
        :idna.encode(:idna.decode(chars)) == chars

      _ ->
        true
    end
  catch
    _, _ -> false
  end

  defp valid_origin_label?(_), do: false

  defp valid_hostname?(host, allow_underscore? \\ false) do
    (allow_underscore? or not String.contains?(host, "_")) and
      Regex.match?(
        ~r/\A[a-z0-9_]([a-z0-9_-]*[a-z0-9_])?(\.[a-z0-9_]([a-z0-9_-]*[a-z0-9_])?)*\.?\z/i,
        host
      )
  end

  defp skip_entry(entry) do
    Logger.warning(
      "Pleroma.HTTP.Guard: allow entry #{inspect(entry)} ignored. " <>
        ~s(Expected an origin such as "http://127.0.0.1:8080")
    )

    []
  end

  defp refuse(host, ip) do
    address = ip |> :inet.ntoa() |> to_string()

    Logger.warning(
      "Outbound fetch refused: #{host} is #{address}, which is not a public address. " <>
        "If it is one of this instance's own endpoints, add it to " <>
        "config :pleroma, Pleroma.HTTP.Guard, allow: [...]"
    )

    :telemetry.execute([:pleroma, :http, :guard, :blocked], %{count: 1}, %{
      host: host,
      address: address,
      reason: :private_address
    })

    {:error, {:blocked_destination, :private_address}}
  end

  # Compile-time only, so ConfigDB cannot replace the lookup.
  @resolver Application.compile_env(:pleroma, [__MODULE__, :resolver], __MODULE__.InetResolver)
  defp resolver, do: @resolver
end

defmodule Pleroma.HTTP.Guard.InetResolver do
  @moduledoc """
  The guard's DNS lookup returns both address families, IPv4 first. Both lookups run at once
  and share the pool's connect timeout. A family that does not answer in time counts as
  that family's lookup error. When one family answers and the other fails with anything but
  `:nxdomain`, the result is `{:partial, answers, reason}`.
  """

  @spec getaddrs(charlist() | String.t()) ::
          {:ok, [:inet.ip_address()]}
          | {:partial, [:inet.ip_address(), ...], term()}
          | {:error, term()}
  def getaddrs(host) do
    timeout = Pleroma.Config.get([:connections_pool, :connect_timeout], 5_000)
    getaddrs(host, timeout, &:inet.getaddrs/3)
  end

  @doc false
  def getaddrs(host, timeout, lookup) do
    host = to_charlist(host)

    [v4, v6] =
      [:inet, :inet6]
      |> Enum.map(fn family -> Task.async(fn -> lookup.(host, family, timeout) end) end)
      |> Task.yield_many(timeout: timeout, on_timeout: :kill_task)
      |> Enum.map(fn
        {_task, {:ok, result}} -> result
        {_task, _timeout_or_exit} -> {:error, :timeout}
      end)

    case {v4, v6} do
      {{:ok, v4}, {:ok, v6}} -> {:ok, v4 ++ v6}
      {{:ok, [_ | _]} = ok, {:error, :nxdomain}} -> ok
      {{:error, :nxdomain}, {:ok, [_ | _]} = ok} -> ok
      {{:ok, [_ | _] = ips}, {:error, reason}} -> {:partial, ips, reason}
      {{:error, reason}, {:ok, [_ | _] = ips}} -> {:partial, ips, reason}
      {{:error, reason} = error, _} when reason != :nxdomain -> error
      {_, {:error, reason} = error} when reason != :nxdomain -> error
      _ -> {:error, :nxdomain}
    end
  end
end
