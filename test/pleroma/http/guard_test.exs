# The outbound-fetch guard's address rules, allowlist and resolver.
defmodule Pleroma.HTTP.GuardTest do
  use Pleroma.DataCase, async: false

  import ExUnit.CaptureLog
  import Mock
  import Mox

  alias Pleroma.HTTP.Guard
  alias Pleroma.Object.Fetcher
  alias Pleroma.Web.ActivityPub.Publisher
  alias Pleroma.Web.Plugs.UploadedMedia

  @dual_stack_host ~c"guard-dual-stack.invalid"
  @public_a {93, 184, 216, 34}
  @public_aaaa {0x2606, 0x4700, 0, 0, 0, 0, 0, 0x1111}
  @private_aaaa {0xFD00, 0, 0, 0, 0, 0, 0, 1}

  defmodule Resolver do
    # Answers from the test's table; a name not in it does not resolve.
    def getaddrs(host) do
      case :persistent_term.get({__MODULE__, :answers}, %{}) |> Map.fetch(to_string(host)) do
        {:ok, {:error, _} = error} -> error
        {:ok, addresses} -> {:ok, addresses}
        :error -> {:error, :nxdomain}
      end
    end

    def answer(table), do: :persistent_term.put({__MODULE__, :answers}, table)
  end

  defmodule PublicResolver do
    def getaddrs(_host), do: {:ok, [{93, 184, 216, 34}]}
  end

  defmodule SlowAaaaResolver do
    # The A record answers at once; the AAAA lookup never answers.
    def getaddrs(host) do
      Guard.InetResolver.getaddrs(host, 50, fn
        _host, :inet, _timeout -> {:ok, [{93, 184, 216, 34}]}
        _host, :inet6, _timeout -> Process.sleep(:infinity)
      end)
    end
  end

  setup do
    clear_config([Guard.TestResolver, :delegate], Resolver)
    clear_config([Guard, :allow], [])
    on_exit(fn -> :persistent_term.erase({Resolver, :answers}) end)
    :ok
  end

  describe "blocked_address?/1" do
    # F10. IPv6 documentation and SRv6 SID ranges are blocked.
    for address <- ["3fff:fff::1", "5f00:ffff::1"] do
      test "refuses reserved IPv6 address #{address}" do
        {:ok, ip} = :inet.parse_address(to_charlist(unquote(address)))
        assert Guard.blocked_address?(ip)
      end
    end

    test "refuses every private, loopback, link-local, CGNAT, metadata and reserved IPv4 range" do
      for ip <- [
            {0, 0, 0, 0},
            {10, 1, 2, 3},
            {100, 64, 0, 1},
            {100, 127, 255, 254},
            {100, 100, 100, 200},
            {127, 0, 0, 1},
            {127, 255, 255, 254},
            {169, 254, 169, 254},
            {172, 16, 0, 1},
            {172, 31, 255, 255},
            {192, 0, 0, 1},
            {192, 0, 2, 1},
            {192, 168, 1, 1},
            {198, 18, 0, 1},
            {198, 51, 100, 1},
            {203, 0, 113, 1},
            {224, 0, 0, 1},
            {239, 255, 255, 250},
            {240, 0, 0, 1},
            {255, 255, 255, 255}
          ] do
        assert Guard.blocked_address?(ip), "#{:inet.ntoa(ip)} should be blocked"
      end
    end

    test "lets public IPv4 through, including the neighbours of blocked ranges" do
      for ip <- [
            {1, 1, 1, 1},
            {8, 8, 8, 8},
            {100, 63, 255, 255},
            {100, 128, 0, 0},
            {172, 15, 255, 255},
            {172, 32, 0, 0},
            {192, 167, 255, 255},
            {192, 169, 0, 0},
            {104, 16, 0, 1}
          ] do
        refute Guard.blocked_address?(ip), "#{:inet.ntoa(ip)} should be allowed"
      end
    end

    test "refuses IPv6 loopback, unspecified, ULA, link-local, site-local, multicast and documentation" do
      for s <- [
            "::",
            "::1",
            "fc00::1",
            "fd00:ec2::254",
            "fe80::1",
            "fec0::1",
            "ff02::1",
            "2001:db8::1",
            "100::1",
            "2001::1",
            "64:ff9b:1::1"
          ] do
        {:ok, ip} = :inet.parse_address(to_charlist(s))
        assert Guard.blocked_address?(ip), "#{s} should be blocked"
      end
    end

    test "IPv6 forms that carry an IPv4 address are judged by that address" do
      for {s, blocked} <- [
            {"::ffff:127.0.0.1", true},
            {"::ffff:10.0.0.1", true},
            {"::ffff:169.254.169.254", true},
            {"::ffff:8.8.8.8", false},
            {"::127.0.0.1", true},
            {"64:ff9b::7f00:1", true},
            {"64:ff9b::808:808", false},
            {"2002:7f00:1::1", true},
            {"2002:808:808::1", false}
          ] do
        {:ok, ip} = :inet.parse_address(to_charlist(s))
        assert Guard.blocked_address?(ip) == blocked, "#{s} blocked should be #{blocked}"
      end
    end

    test "lets public IPv6 through" do
      for s <- ["2606:4700:4700::1111", "2a00:1450:4001:81b::200e"] do
        {:ok, ip} = :inet.parse_address(to_charlist(s))
        refute Guard.blocked_address?(ip), "#{s} should be allowed"
      end
    end
  end

  describe "check_url/1" do
    test "a literal private address is refused without a lookup" do
      assert {:error, {:blocked_destination, :private_address}} =
               Guard.check_url("http://127.0.0.1:9100/metrics")

      assert {:error, {:blocked_destination, :private_address}} =
               Guard.check_url("http://[::1]/")

      assert {:error, {:blocked_destination, :private_address}} =
               Guard.check_url("http://[::ffff:169.254.169.254]/latest/meta-data/")
    end

    test "a hostname that resolves to a private address is refused" do
      Resolver.answer(%{"internal.example" => [{10, 0, 0, 5}]})

      assert {:error, {:blocked_destination, :private_address}} =
               Guard.check_url("https://internal.example/admin")
    end

    test "a hostname with one private answer among public ones is refused" do
      Resolver.answer(%{"mixed.example" => [{93, 184, 216, 34}, {127, 0, 0, 1}]})

      assert {:error, {:blocked_destination, :private_address}} =
               Guard.check_url("https://mixed.example/")
    end

    test "runtime config cannot replace the resolver" do
      Resolver.answer(%{"internal.example" => [{10, 0, 0, 5}]})
      clear_config([Guard, :resolver], PublicResolver)

      assert {:error, {:blocked_destination, :private_address}} =
               Guard.check_url("https://internal.example/admin")
    end

    test "a public hostname passes" do
      Resolver.answer(%{"public.example" => [{93, 184, 216, 34}]})
      assert :ok = Guard.check_url("https://public.example/page")
      assert :ok = Guard.check_url(URI.parse("https://public.example/page"))
    end

    test "a name that does not resolve returns the lookup error" do
      assert {:error, :nxdomain} = Guard.check_url("https://nowhere.example/")
    end

    test "anything but http and https, or a URL without a host, is refused" do
      for url <- [
            "ftp://public.example/",
            "file:///etc/passwd",
            "gopher://x/",
            "/relative",
            "http://"
          ] do
        assert {:error, {:blocked_destination, :invalid_url}} = Guard.check_url(url), url
      end
    end
  end

  # F12. The default check refuses either family's private answers.
  test "the default check refuses a hostname with a public A record and a private AAAA record" do
    url = dual_stack_url(@private_aaaa)

    assert {:error, {:blocked_destination, :private_address}} = Guard.check_url(url)
  end

  # F12. A dual-stack public hostname keeps its IPv4 answers first.
  test "the default check accepts both public DNS families and orders IPv4 first" do
    url = dual_stack_url(@public_aaaa)

    assert :ok = Guard.check_url(url)
    assert {:ok, [@public_a, @public_aaaa]} = Guard.addresses(URI.parse(url))
  end

  # OTP's local host table supplies both families without external DNS.
  defp dual_stack_url(aaaa) do
    clear_config([Guard.TestResolver, :delegate], Guard.InetResolver)
    previous_lookup = :inet_db.res_option(:lookup)

    on_exit(fn ->
      :inet_db.del_host(@public_a)
      :inet_db.del_host(aaaa)
      :inet_db.set_lookup(previous_lookup)
    end)

    :ok = :inet_db.set_lookup([:file])
    :ok = :inet_db.add_host(@public_a, [@dual_stack_host])
    :ok = :inet_db.add_host(aaaa, [@dual_stack_host])

    "https://#{@dual_stack_host}/"
  end

  describe "Hackney guard" do
    setup do
      use_adapter(Tesla.Adapter.Hackney)
      clear_config(:test_url_encoding, true)
      # The rollback adapter exercises the production middleware stack.
      clear_config(:env, :prod)
      :ok
    end

    # F2. Every redirect hop is checked before transport.
    test "a redirect out of an allowed origin is checked" do
      clear_config([Guard, :allow], ["http://127.0.0.1:9876"])
      first = "http://127.0.0.1:9876/first"
      second = "http://127.0.0.1:9877/second"
      owner = self()

      with_mock :hackney, [:passthrough],
        request: fn :get, url, _headers, _body, opts ->
          send(owner, {:adapter_request, url})
          refute Keyword.has_key?(opts, :guard_policy)

          case url do
            ^first -> {:ok, 302, [{"location", second}], ""}
            ^second -> {:ok, 200, [], ""}
          end
        end do
        result = Pleroma.HTTP.get(first)

        assert_received {:adapter_request, ^first}
        refute_received {:adapter_request, ^second}
        assert {:error, {:blocked_destination, :private_address}} = result
      end
    end

    test "Hackney uses proxy-only suffixes when an explicit proxy is configured" do
      url = "http://hidden.onion/"
      proxy = {:socks5, ~c"proxy.invalid", 9050}

      with_mock :hackney, [:passthrough],
        request: fn
          :get, ^url, _, _, opts ->
            assert opts[:proxy] == proxy
            {:ok, 200, [], ""}

          _, _, _, _, _ ->
            {:error, :unexpected_transport_call}
        end do
        assert {:ok, %{status: 200}} = Pleroma.HTTP.get(url, [], proxy: proxy)
        assert {:error, :nxdomain} = Pleroma.HTTP.get(url, [], proxy: false)

        assert {:error, :nxdomain} =
                 Pleroma.HTTP.get(url, [],
                   proxy: proxy,
                   connect_options: [socks5_resolve: :local]
                 )

        assert {:ok, %{status: 200}} =
                 Pleroma.HTTP.get(url, [],
                   proxy: proxy,
                   socks5_resolve: :remote,
                   connect_options: [socks5_resolve: :local]
                 )

        assert {:error, :nxdomain} =
                 Pleroma.HTTP.get("http://unresolved.invalid/", [], proxy: proxy)
      end
    end

    test "both guarded Hackney paths preserve the request URL" do
      url = "http://BÜCHER.internal:8080/fixture"
      Resolver.answer(%{"xn--bcher-kva.internal" => [@public_a]})
      owner = self()

      with_mock :hackney, [:passthrough],
        request: fn :get, request_url, _, _, _ ->
          send(owner, {:transport_url, request_url})
          {:error, :test_transport}
        end do
        assert {:error, :test_transport} = Pleroma.HTTP.get(url)

        assert {:error, :test_transport} =
                 Pleroma.ReverseProxy.Client.Hackney.request(:get, url, [], "")

        assert_received {:transport_url, ^url}
        assert_received {:transport_url, ^url}
      end
    end

    test "a Unicode object fetch without a redirect keeps its original domain" do
      id = "http://bücher.invalid/objects/fixture"
      Resolver.answer(%{"xn--bcher-kva.invalid" => [@public_a]})
      object = %{"id" => id, "type" => "Note", "content" => "fixture"}

      with_mock :hackney, [:passthrough],
        request: fn :get, _url, _, _, _ ->
          {:ok, 200, [{"content-type", "application/activity+json"}], Jason.encode!(object)}
        end do
        assert {:ok, ^object} = Fetcher.fetch_and_contain_remote_object_from_id(id)
      end
    end

    test "the Hackney reverse proxy uses its own proxy option for the suffix rule" do
      url = "http://hidden.onion/"
      proxy = {:socks5, ~c"proxy.invalid", 9050}
      client = Pleroma.ReverseProxy.Client.Hackney
      clear_config([:http, :proxy_url], proxy)

      with_mock :hackney, [:passthrough],
        request: fn :get, ^url, _, _, opts ->
          assert opts[:proxy] == proxy
          {:error, :test_transport}
        end do
        assert {:error, :test_transport} = Pleroma.HTTP.get(url)
        assert {:error, :nxdomain} = client.request(:get, url, [], "")
        assert {:error, :test_transport} = client.request(:get, url, [], "", proxy: proxy)
        assert {:error, :nxdomain} = client.request(:get, url, [], "", proxy: false)
      end
    end

    # F12. A private AAAA answer blocks the default Hackney request.
    test "refuses a mixed-family hostname before dispatching to Hackney" do
      url = dual_stack_url(@private_aaaa)

      with_mock :hackney, [:passthrough],
        request: fn _, _, _, _, _ -> {:error, :unexpected_transport_call} end do
        result = Pleroma.HTTP.get(url)

        refute called(:hackney.request(:_, :_, :_, :_, :_))
        assert {:error, {:blocked_destination, :private_address}} = result
      end
    end

    # F12. A private AAAA answer blocks the Hackney reverse proxy request.
    test "the reverse proxy refuses a mixed-family hostname before dispatching to Hackney" do
      url = dual_stack_url(@private_aaaa)

      with_mock :hackney, [:passthrough],
        request: fn _, _, _, _, _ -> {:error, :unexpected_transport_call} end do
        result =
          Pleroma.ReverseProxy.Client.Hackney.request(:get, url, [], "", follow_redirect: false)

        refute called(:hackney.request(:_, :_, :_, :_, :_))
        assert {:error, {:blocked_destination, :private_address}} = result
      end
    end
  end

  describe "exemptions" do
    test "an exempt request is exempt on its own origin only" do
      marker = Guard.exempt(URI.parse("http://search.internal:7700/indexes"))

      assert Guard.hop_policy(marker, "http://search.internal:7700/other") == false
      assert {:guarded, _} = Guard.hop_policy(marker, "http://search.internal:7701/")
      assert {:guarded, _} = Guard.hop_policy(marker, "https://search.internal:7700/")
      assert {:guarded, _} = Guard.hop_policy(marker, "http://elsewhere.example/")
    end

    test "an exempt URL that is not an http(s) URL covers that exact URL only" do
      marker = Guard.exempt_url("search.internal:7700/indexes")

      assert Guard.hop_policy(marker, "search.internal:7700/indexes") == false

      encoded = Guard.exempt_url("http+unix://%2Frun%2Fbuild.sock/%62undles/frontend.zip")

      assert Guard.hop_policy(encoded, "http+unix://%2Frun%2Fbuild.sock/bundles/frontend.zip") ==
               false

      unix = Guard.exempt_url("http+unix://%2Frun%2Fsearch.sock/indexes?verbose")
      assert Guard.hop_policy(unix, "http+unix://%2Frun%2Fsearch.sock/indexes?verbose=") == false
      assert {:guarded, _} = Guard.hop_policy(unix, "http+unix://%2Frun%2Fother.sock/indexes")
      assert {:guarded, _} = Guard.hop_policy(marker, "http://search.internal:7700/indexes")
    end
  end

  describe "own origins" do
    test "the S3 public endpoint is an own origin only while S3 is the uploader" do
      clear_config([Pleroma.Upload, :uploader], Pleroma.Uploaders.Local)
      clear_config([Pleroma.Uploaders.S3, :public_endpoint], "https://assets.example:8443")
      Resolver.answer(%{"assets.example" => [{10, 0, 0, 5}]})

      assert {:error, {:blocked_destination, :private_address}} =
               Guard.check_url("https://assets.example:8443/file.png")
    end

    # F7. The endpoint origin uses the resolved IP even when it is private.
    test "allows the endpoint origin at its configured scheme and port" do
      origin = Pleroma.Web.Endpoint.url()
      uri = URI.parse(origin)
      ip = {127, 0, 0, 2}
      Resolver.answer(%{uri.host => [ip]})

      assert {:error, {:blocked_destination, :private_address}} =
               Guard.check_url(%{uri | port: uri.port + 1, authority: nil})

      assert {:ok, [^ip]} = Guard.addresses(URI.parse(origin <> "/media/file.png"))
    end

    # F7. The media origins are read from current configuration.
    for key <- [
          [:media_proxy, :base_url],
          [Pleroma.Upload, :base_url],
          [Pleroma.Uploaders.S3, :public_endpoint],
          [:media_preview_proxy, :base_url]
        ] do
      test "allows the current origin of #{inspect(key)} at its configured scheme and port" do
        clear_config([Pleroma.Upload, :uploader], Pleroma.Uploaders.S3)
        clear_config(unquote(key), "https://assets.example:8443/configured/path")
        ip = {10, 0, 0, 5}
        Resolver.answer(%{"assets.example" => [ip], "new-assets.example" => [ip]})

        assert {:error, {:blocked_destination, :private_address}} =
                 Guard.check_url("http://assets.example:8443/file.png")

        assert {:error, {:blocked_destination, :private_address}} =
                 Guard.check_url("https://assets.example:8444/file.png")

        assert {:ok, [^ip]} = Guard.addresses(URI.parse("https://assets.example:8443/file.png"))

        Pleroma.Config.put(unquote(key), "https://new-assets.example:8443")

        assert {:error, {:blocked_destination, :private_address}} =
                 Guard.check_url("https://assets.example:8443/file.png")

        assert {:ok, [^ip]} =
                 Guard.addresses(URI.parse("https://new-assets.example:8443/file.png"))
      end
    end
  end

  describe "Gun request validation" do
    setup do
      use_adapter(Tesla.Adapter.Gun)
      :ok
    end

    # F12. Gun rejects the name before opening a connection.
    test "refuses a public A record paired with a private AAAA record before Gun opens a socket" do
      url = dual_stack_url(@private_aaaa)
      clear_config([Pleroma.Gun], Pleroma.GunMock)
      owner = self()

      stub(Pleroma.GunMock, :open, fn ip, _port, _opts ->
        send(owner, {:gun_open, ip})
        {:error, :unexpected_transport_call}
      end)

      result = Pleroma.HTTP.get(url)

      refute_received {:gun_open, _}
      assert {:error, {:blocked_destination, :private_address}} = result
    end

    # F9. Invalid guarded URLs return a refusal before adapter options.
    for url <- ["ftp://public.example/file", "http:/file"] do
      test "refuses #{url} through Pleroma.HTTP" do
        assert {:error, {:blocked_destination, :invalid_url}} =
                 Pleroma.HTTP.get(unquote(url))
      end
    end

    # F9. The pool middleware refuses a hop with no host.
    test "refuses a hostless hop before computing the connection key" do
      env = %Tesla.Env{url: "http:/file", opts: [adapter: [guard_policy: true]]}

      assert {:error, {:blocked_destination, :invalid_url}} =
               Pleroma.Tesla.Middleware.ConnectionPool.call(env, [], [])
    end

    # F9. An invalid inbox scheme follows the normal delivery error path.
    test "returns a retryable error for a non-HTTP inbox" do
      activity = Pleroma.Factory.insert(:note_activity)

      prepared =
        Publisher.prepare_one(%{inbox: "ftp://127.0.0.1/inbox", activity_id: activity.id})

      assert {:error, {:error, {:blocked_destination, :invalid_url}}} =
               Publisher.publish_one(prepared)
    end

    # F4. UploadedMedia checks an IPFS gateway with a CID in the hostname.
    test "refuses a proxied upload whose IPFS gateway resolves to a private IP" do
      config = Pleroma.UnstubbedConfigMock
      stub_with(config, Pleroma.Test.StaticConfig)

      stub(config, :get, fn
        [Pleroma.Upload, :uploader] -> Pleroma.Uploaders.IPFS
        [Pleroma.Upload, :base_url] -> nil
        [Pleroma.Uploaders.IPFS, :public_endpoint] -> nil
        [Pleroma.Uploaders.IPFS, :get_gateway_url] -> "http://{CID}.gateway.invalid/file.png"
        key -> Pleroma.Test.StaticConfig.get(key)
      end)

      clear_config([Pleroma.Upload, :uploader], Pleroma.Uploaders.IPFS)
      clear_config([Pleroma.Upload, :proxy_remote], true)
      clear_config([Pleroma.Upload, :base_url], nil)
      clear_config([Pleroma.Gun], Pleroma.GunMock)
      Resolver.answer(%{"fixture.gateway.invalid" => [{127, 0, 0, 1}]})
      owner = self()
      handler = {__MODULE__, owner}

      :ok =
        :telemetry.attach(
          handler,
          [:pleroma, :http, :guard, :blocked],
          fn _event, _measurements, metadata, pid -> send(pid, {:blocked, metadata}) end,
          owner
        )

      on_exit(fn -> :telemetry.detach(handler) end)

      stub(Pleroma.GunMock, :open, fn host, port, _opts ->
        send(owner, {:gun_open, host, port})
        {:error, :unexpected_transport_call}
      end)

      conn = UploadedMedia.call(Plug.Test.conn(:get, "/media/fixture"), UploadedMedia.init([]))

      assert conn.halted
      assert conn.status in 400..599
      refute_received {:gun_open, _, _}
      assert_received {:blocked, %{host: "fixture.gateway.invalid", reason: :private_address}}
    end
  end

  defp use_adapter(adapter) do
    previous = Application.fetch_env!(:tesla, :adapter)
    Application.put_env(:tesla, :adapter, adapter)
    on_exit(fn -> Application.put_env(:tesla, :adapter, previous) end)
  end

  describe "the allowlist" do
    test "an allowed origin passes only that origin" do
      clear_config([Guard, :allow], ["http://127.0.0.1:5001"])

      assert :ok = Guard.check_url("http://127.0.0.1:5001/x")

      for url <- [
            "http://127.0.0.1:8080/",
            "https://127.0.0.1:5001/",
            "http://127.0.0.2:5001/"
          ] do
        assert {:error, {:blocked_destination, :private_address}} = Guard.check_url(url)
      end
    end

    test "origin entries support default ports, names and bracketed IPv6" do
      clear_config([Guard, :allow], [
        "https://Search.Internal",
        "http://[::1]",
        "https://localhost.invalid"
      ])

      Resolver.answer(%{"search.internal" => [{192, 168, 5, 5}, @private_aaaa]})

      assert {:ok, [{192, 168, 5, 5}, @private_aaaa]} =
               Guard.addresses(URI.parse("https://SEARCH.internal:443/"))

      assert :ok = Guard.check_url("http://[::1]:80/")
      assert {:error, :nxdomain} = Guard.check_url("https://localhost.invalid/")
    end

    test "an origin can use a host with an underscore" do
      clear_config([Guard, :allow], ["http://ipfs_gateway:8080"])
      Resolver.answer(%{"ipfs_gateway" => [{127, 0, 0, 1}]})

      assert {:ok, [{127, 0, 0, 1}]} =
               Guard.addresses(URI.parse("http://IPFS_GATEWAY:8080/ipfs/fixture"))

      assert {:error, {:blocked_destination, :private_address}} =
               Guard.check_url("http://ipfs_gateway:8081/ipfs/fixture")
    end

    test "Unicode and ASCII hostnames share an origin and resolve by ASCII name" do
      clear_config([Guard, :allow], ["http://bücher.internal:8080"])
      Resolver.answer(%{"xn--bcher-kva.internal" => [{127, 0, 0, 1}]})

      for host <- ["bücher.internal", "xn--bcher-kva.internal"] do
        url = "http://#{host}:8080/ipfs/fixture"
        assert :ok = Guard.check_url(url)
        assert :ok = Guard.check_proxied(url)
      end
    end

    test "a root-dotted hostname resolves and matches by its ASCII name" do
      clear_config([Guard, :allow], ["http://xn--bcher-kva.invalid:8080"])
      Resolver.answer(%{"xn--bcher-kva.invalid" => [{127, 0, 0, 1}]})
      url = "http://BÜCHER.invalid.:8080/ipfs/fixture"

      assert :ok = Guard.check_url(url)
      assert :ok = Guard.check_proxied(url)
    end

    # Some HTTP clients resolve the escaped name as written, others decode it first, so the
    # name checked here could differ from the one resolved.
    test "a percent-encoded hostname is refused" do
      Resolver.answer(%{
        "127.attacker.invalid" => [{93, 184, 216, 34}],
        "b\u00fccher.invalid" => [{93, 184, 216, 34}]
      })

      for host <- ["%31%32%37.attacker.invalid", "b%C3%BCcher.invalid"] do
        url = "http://#{host}/"
        assert {:error, {:blocked_destination, :invalid_url}} = Guard.check_url(url)
        assert {:error, {:blocked_destination, :invalid_url}} = Guard.check_proxied(url)
      end
    end

    for {description, entry} <- [
          {"leading whitespace", " http://gateway.invalid"},
          {"trailing whitespace", "http://gateway.invalid "},
          {"a label over 63 bytes", "http://#{String.duplicate("a", 64)}.invalid"},
          {"an invalid punycode label", "http://XN--A.invalid"}
        ] do
      test "warns and skips an allow entry with #{description}" do
        entry = unquote(entry)
        clear_config([Guard, :allow], [entry])

        assert capture_log(fn -> Guard.policy() end) =~ "allow entry #{inspect(entry)} ignored"
      end
    end

    test "accepts an allow entry with a 63-byte label" do
      host = String.duplicate("a", 63) <> ".invalid"
      clear_config([Guard, :allow], ["http://#{host}"])
      Resolver.answer(%{host => [{127, 0, 0, 1}]})

      assert :ok = Guard.check_url("http://#{host}/")
    end

    test "an entry that is not an origin is skipped with a warning" do
      entries = [
        "127.0.0.1",
        "10.0.0.0/8",
        "search.internal",
        "http://127.0.0.1/",
        "http://127.0.0.1?",
        "http://127.0.0.1#",
        "http://user@127.0.0.1",
        "http://127.0.0.1:",
        "http://127.0.0.1:bad",
        "http://127.0.0.1:80bad",
        "http://127.0.0.1:+80",
        "http://127.0.0.1:65536",
        "http://bad host:80",
        "http://bad%20host:80",
        "http://a!b:80",
        "http://🚀.internal:80",
        "http://::1",
        "http://[not-ipv6]",
        "http://[bad::foo]",
        "http://[::1]bad",
        "ftp://127.0.0.1",
        <<255>>,
        42
      ]

      clear_config([Guard, :allow], entries)
      Resolver.answer(%{"search.internal" => [{10, 0, 0, 1}]})

      log =
        capture_log(fn ->
          assert {:error, {:blocked_destination, :private_address}} =
                   Guard.check_url("http://127.0.0.1/")

          assert {:error, {:blocked_destination, :private_address}} =
                   Guard.check_url("http://search.internal/")
        end)

      for entry <- entries do
        assert log =~ "allow entry #{inspect(entry)}"
      end

      assert log =~ "http://127.0.0.1:8080"
    end
  end

  describe "addresses/1 (what a connection may use)" do
    test "puts IPv4 answers first, keeping the resolver's order within a family" do
      v6 = {0x2606, 0x4700, 0, 0, 0, 0, 0, 0x1111}

      Resolver.answer(%{
        "dual.example" => [v6, {93, 184, 216, 34}, {93, 184, 216, 35}],
        "v6.example" => [v6]
      })

      assert {:ok, [{93, 184, 216, 34}, {93, 184, 216, 35}, ^v6]} =
               Guard.addresses(URI.parse("https://dual.example/"))

      assert {:ok, [^v6]} = Guard.addresses(URI.parse("https://v6.example/"))
    end

    test "a literal address is its own only address" do
      assert {:ok, [{93, 184, 216, 34}]} = Guard.addresses(URI.parse("http://93.184.216.34/"))
    end
  end

  describe "check_proxied/1" do
    test "through a proxy, a name that does not resolve locally is refused" do
      assert {:error, :nxdomain} = Guard.check_proxied(URI.parse("http://unresolved.invalid/"))
    end

    test "without a proxy, a .onion name is refused" do
      assert {:error, :nxdomain} = Guard.check_url("http://hidden.onion/")
    end

    test "suffix match is on a label boundary" do
      clear_config([Guard, :proxy_resolved_suffixes], [".Overlay", ".onion"])
      assert :ok = Guard.check_proxied(URI.parse("http://a.OVERLAY./"))
      assert {:error, :nxdomain} = Guard.check_proxied("http://a.overlay../")

      for host <- ["overlay", ".overlay", "onion", ".onion"] do
        assert {:error, :nxdomain} = Guard.check_proxied(URI.parse("http://#{host}/"))
      end

      assert {:error, :nxdomain} = Guard.check_proxied(URI.parse("http://aoverlay/"))
      assert {:error, :nxdomain} = Guard.check_proxied(URI.parse("http://hidden.i2p/"))
    end

    test "suffix hosts check local answers and fall back only when none are found" do
      Resolver.answer(%{
        "public.onion" => [@public_aaaa, @public_a],
        "mixed.onion" => [@public_a, @private_aaaa],
        "empty.onion" => [],
        "timeout.onion" => {:error, :timeout}
      })

      policy = Guard.policy()

      assert {:ok, [@public_a, @public_aaaa]} =
               Guard.proxied_addresses("http://public.onion/", policy)

      assert {:error, {:blocked_destination, :private_address}} =
               Guard.check_proxied("http://mixed.onion/")

      assert {:ok, :proxy_resolved} = Guard.proxied_addresses("http://empty.onion/", policy)
      assert {:error, :timeout} = Guard.check_proxied("http://timeout.onion/")
    end

    test "a proxied name with a private answer and a private literal are refused" do
      clear_config([Guard, :proxy_resolved_suffixes], [".1"])
      Resolver.answer(%{"internal.example" => [{10, 0, 0, 5}]})

      assert {:error, {:blocked_destination, :private_address}} =
               Guard.check_proxied(URI.parse("http://internal.example/"))

      for host <- ["127.0.0.1", "127.0.0.1."] do
        assert {:error, {:blocked_destination, :private_address}} =
                 Guard.check_proxied(URI.parse("http://#{host}/"))
      end
    end
  end

  describe "a family that times out" do
    setup do
      clear_config([Guard.TestResolver, :delegate], SlowAaaaResolver)
      :ok
    end

    test "refuses the name where the adapter resolves it again" do
      assert {:error, :timeout} = Guard.check_url("https://slow.example/")
      assert {:error, :timeout} = Guard.check_proxied("https://slow.example/")
      assert {:error, :timeout} = Guard.proxied_addresses("https://slow.example/", Guard.policy())
    end

    test "leaves the other family's answers for a pinned Gun connection" do
      assert {:ok, [@public_a]} = Guard.addresses(URI.parse("https://slow.example/"))
    end
  end

  describe "InetResolver" do
    test "looks up both families at once" do
      lookup = fn _host, family, _timeout ->
        Process.sleep(100)
        if family == :inet, do: {:ok, [@public_a]}, else: {:ok, [@public_aaaa]}
      end

      assert {:ok, [@public_a, @public_aaaa]} =
               Guard.InetResolver.getaddrs(~c"both.example", 150, lookup)
    end

    test "a family that times out leaves the other family's answers" do
      lookup = fn
        _host, :inet, _timeout -> {:ok, [@public_a]}
        _host, :inet6, _timeout -> Process.sleep(:infinity)
      end

      assert {:partial, [@public_a], :timeout} =
               Guard.InetResolver.getaddrs(~c"slow.example", 50, lookup)
    end

    test "a name refuses when both families time out" do
      lookup = fn _host, _family, _timeout -> Process.sleep(:infinity) end
      assert {:error, :timeout} = Guard.InetResolver.getaddrs(~c"slow.example", 50, lookup)
    end
  end
end
