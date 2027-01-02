# Every fetch path a post, a federated object or a profile can point at,
# run on real Gun against a loopback origin. Before the guard each of these reached the origin and
# several echoed what it served (the rich-media card, the media proxy, the preview). Tesla.Mock
# skips the adapter and the pool, so it cannot show any of this.
defmodule Pleroma.HTTP.GuardGunTest do
  use Pleroma.Web.ConnCase, async: false

  import Mox
  import Pleroma.Factory

  alias Pleroma.Helpers.MediaHelper
  alias Pleroma.HTTP.Guard
  alias Pleroma.Instances.Instance
  alias Pleroma.Object.Fetcher
  alias Pleroma.Web.ActivityPub.Publisher
  alias Pleroma.Web.MediaProxy
  alias Pleroma.Web.Plugs.UploadedMedia
  alias Pleroma.Web.RichMedia.Helpers, as: RichMedia

  @secret "INTERNAL-SECRET"

  defmodule Origin do
    @behaviour Plug

    def init(opts), do: opts

    def call(conn, _opts) do
      if test = :persistent_term.get({__MODULE__, :test_pid}, nil) do
        send(test, {:origin_hit, conn.request_path, Plug.Conn.get_req_header(conn, "host")})
      end

      serve(conn)
    end

    defp serve(%{request_path: "/to/" <> target} = conn) do
      conn
      |> Plug.Conn.put_resp_header("location", URI.decode_www_form(target))
      |> Plug.Conn.send_resp(302, "")
    end

    defp serve(%{request_path: "/obj"} = conn) do
      body =
        Jason.encode!(%{
          "@context" => "https://www.w3.org/ns/activitystreams",
          "id" => "http://#{conn.host}:#{conn.port}/obj",
          "type" => "Note",
          "content" => "INTERNAL-SECRET"
        })

      conn
      |> Plug.Conn.put_resp_content_type("application/activity+json")
      |> Plug.Conn.send_resp(200, body)
    end

    defp serve(%{request_path: "/img" <> _} = conn) do
      conn
      |> Plug.Conn.put_resp_content_type("image/png")
      |> Plug.Conn.send_resp(200, "\x89PNG\r\n\x1a\nINTERNAL-SECRET")
    end

    defp serve(%{request_path: "/v.m3u8"} = conn) do
      playlist = """
      #EXTM3U
      #EXT-X-VERSION:3
      #EXT-X-TARGETDURATION:1
      #EXTINF:1,
      seg.ts
      #EXT-X-ENDLIST
      """

      conn
      |> Plug.Conn.put_resp_content_type("application/vnd.apple.mpegurl")
      |> Plug.Conn.send_resp(200, playlist)
    end

    defp serve(%{request_path: "/seg.ts"} = conn), do: Plug.Conn.send_resp(conn, 404, "")

    defp serve(%{request_path: "/emoji/manifest.json"} = conn) do
      zip = File.read!("test/fixtures/emoji/packs/blank.png.zip")
      base = "http://#{conn.host}:#{conn.port}/emoji"

      manifest = %{
        "finmoji" => %{
          "src" => base <> "/pack.zip",
          "src_sha256" => :crypto.hash(:sha256, zip) |> Base.encode16(),
          "files" => "files.json"
        }
      }

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(200, Jason.encode!(manifest))
    end

    defp serve(%{request_path: "/emoji/pack.zip"} = conn),
      do: Plug.Conn.send_resp(conn, 200, File.read!("test/fixtures/emoji/packs/blank.png.zip"))

    defp serve(%{request_path: "/emoji/files.json"} = conn),
      do: Plug.Conn.send_resp(conn, 200, File.read!("test/fixtures/emoji/packs/finmoji.json"))

    defp serve(%{request_path: "/manifest.json"} = conn) do
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(200, "{}")
    end

    defp serve(conn) do
      html =
        ~s(<html><head><title>INTERNAL-SECRET</title><meta property="og:title" content="INTERNAL-SECRET">) <>
          ~s(<link rel="icon" href="/img/favicon.png"><link rel="me" href="https://example.com/users/me"></head></html>)

      conn
      |> Plug.Conn.put_resp_content_type("text/html")
      |> Plug.Conn.send_resp(200, html)
    end
  end

  defmodule Resolver do
    # The test's answers first, then the system's.
    def getaddrs(host) do
      table = :persistent_term.get({__MODULE__, :answers}, %{})

      case Map.get(table, to_string(host)) do
        nil ->
          Guard.InetResolver.getaddrs(host)

        [answer | rest] when is_list(answer) ->
          :persistent_term.put({__MODULE__, :answers}, Map.put(table, to_string(host), rest))
          {:ok, answer}

        answer ->
          {:ok, answer}
      end
    end

    def answer(table), do: :persistent_term.put({__MODULE__, :answers}, table)
  end

  setup do
    clear_config([Pleroma.Gun], Pleroma.Gun.API)
    clear_config([Guard, :allow], [])
    clear_config([Guard.TestResolver, :delegate], Resolver)

    adapter = Application.get_env(:tesla, :adapter)
    Application.put_env(:tesla, :adapter, Tesla.Adapter.Gun)
    on_exit(fn -> Application.put_env(:tesla, :adapter, adapter) end)

    :persistent_term.put({Origin, :test_pid}, self())
    on_exit(fn -> :persistent_term.erase({Origin, :test_pid}) end)
    on_exit(fn -> :persistent_term.erase({Resolver, :answers}) end)

    {:ok, server} = Bandit.start_link(plug: Origin, ip: :loopback, port: 0, startup_log: false)
    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)
    {:ok, port: port, base: "http://127.0.0.1:#{port}", named: "http://localhost:#{port}"}
  end

  defp to(target), do: "/to/" <> URI.encode_www_form(target)

  # Real Gun, except for how it opens a connection.
  defp stub_gun_open(open) do
    clear_config([Pleroma.Gun], Pleroma.GunMock)

    Pleroma.GunMock
    |> stub_with(Pleroma.Gun.API)
    |> stub(:open, open)
  end

  describe "Pleroma.HTTP" do
    test "refuses a literal loopback address without connecting", %{base: base} do
      assert {:error, {:blocked_destination, :private_address}} = Pleroma.HTTP.get(base <> "/")
      refute_received {:origin_hit, _, _}
    end

    test "refuses a hostname that resolves to loopback", %{named: named} do
      assert {:error, {:blocked_destination, :private_address}} = Pleroma.HTTP.get(named <> "/")
      refute_received {:origin_hit, _, _}
    end

    test "a redirect out of an allowed origin is checked on Gun", %{base: base, named: named} do
      clear_config([Guard, :allow], [base])

      assert {:error, {:blocked_destination, :private_address}} =
               Pleroma.HTTP.get(base <> to(named <> "/"))

      assert_received {:origin_hit, "/to/" <> _, _}
      refute_received {:origin_hit, "/", _}
    end

    test "connects to the address it checked, not to a second lookup", %{port: port} do
      clear_config([Guard, :allow], ["http://pinned.invalid:#{port}"])
      # The system cannot resolve this name: only the guard's answer can reach the origin.
      Resolver.answer(%{"pinned.invalid" => [{127, 0, 0, 1}]})

      assert {:ok, %{status: 200, body: body}} =
               Pleroma.HTTP.get("http://pinned.invalid:#{port}/page")

      assert body =~ @secret
      assert_received {:origin_hit, "/page", ["pinned.invalid:" <> _]}
    end

    test "a Unicode inbox receives the same Host that was signed" do
      {:ok, listener} =
        :gen_tcp.listen(0, [:binary, active: false, packet: :line, ip: {127, 0, 0, 1}])

      on_exit(fn -> :gen_tcp.close(listener) end)
      {:ok, {_, port}} = :inet.sockname(listener)
      authority = "bücher.invalid:#{port}"
      origin = "http://#{authority}"
      inbox = origin <> "/inbox"
      clear_config([Guard, :allow], [origin])
      Resolver.answer(%{"xn--bcher-kva.invalid" => [{127, 0, 0, 1}]})

      expect(Pleroma.SignatureMock, :sign, fn user, %{host: signed_host} = headers ->
        send(self(), {:signed_host, signed_host})
        Pleroma.Signature.sign(user, headers)
      end)

      activity = insert(:note_activity)
      prepared = Publisher.prepare_one(%{inbox: inbox, activity_id: activity.id})

      # Read the wire headers before a server's Host parser can reject the spelling.
      origin =
        Task.async(fn ->
          {:ok, socket} = :gen_tcp.accept(listener, 2_000)
          {:ok, "POST /inbox HTTP/1.1\r\n"} = :gen_tcp.recv(socket, 0, 2_000)

          headers =
            Stream.repeatedly(fn ->
              {:ok, line} = :gen_tcp.recv(socket, 0, 2_000)
              line
            end)
            |> Enum.take_while(&(&1 != "\r\n"))

          :ok = :inet.setopts(socket, packet: :raw)
          {:ok, _body} = :gen_tcp.recv(socket, byte_size(prepared.json), 2_000)

          :ok =
            :gen_tcp.send(
              socket,
              "HTTP/1.1 200 OK\r\ncontent-length: 0\r\nconnection: close\r\n\r\n"
            )

          :gen_tcp.close(socket)
          headers
        end)

      assert {:ok, %{status: 200, url: ^inbox}} = Publisher.publish_one(prepared)
      assert_received {:signed_host, ^authority}
      headers = Task.await(origin)
      assert "host: #{authority}\r\n" in headers
      assert "signature: #{prepared.signature}\r\n" in headers
    end

    test "Gun uses the original hostname for SNI on a pinned HTTPS connection" do
      origin = "https://bücher.invalid"
      clear_config([Guard, :allow], [origin])
      Resolver.answer(%{"xn--bcher-kva.invalid" => [{127, 0, 0, 1}]})
      owner = self()

      stub_gun_open(fn {127, 0, 0, 1}, 443, opts ->
        send(owner, {:sni, opts.tls_opts[:server_name_indication]})
        {:error, :test_transport}
      end)

      assert {:error, :test_transport} = Pleroma.HTTP.get(origin <> "/page")
      assert_received {:sni, ~c"bücher.invalid"}
    end

    # F1a. A falsy proxy setting still pins a direct connection.
    test "proxy: false connects to the checked IP with the URL's Host header", %{port: port} do
      clear_config([Guard, :allow], ["http://direct.invalid:#{port}"])
      Resolver.answer(%{"direct.invalid" => [{127, 0, 0, 1}]})
      authority = "direct.invalid:#{port}"

      assert {:ok, %{status: 200, body: body}} =
               Pleroma.HTTP.get("http://#{authority}/page", [], proxy: false)

      assert body =~ @secret
      assert_received {:origin_hit, "/page", [^authority]}
    end

    # F7. A configured own origin is eligible for a guarded connection.
    test "connects to the configured media proxy origin without a loopback allow entry", %{
      base: base
    } do
      clear_config([:media_proxy, :base_url], base)

      assert {:ok, %{status: 200}} = Pleroma.HTTP.get(base <> "/page")
      assert_received {:origin_hit, "/page", _}
    end

    test "DNS rebinding: an open connection stays on its checked address, a new one is refused",
         %{port: port} do
      public = {93, 184, 216, 34}
      Resolver.answer(%{"rebind.invalid" => [[public], [{127, 0, 0, 2}]]})
      url = "http://rebind.invalid:#{port}/page"

      # Route the checked public answer to the local fixture without sending network traffic to it.
      stub_gun_open(fn ^public, ^port, opts ->
        Pleroma.Gun.API.open({127, 0, 0, 1}, port, opts)
      end)

      assert {:ok, %{status: 200}} = Pleroma.HTTP.get(url)
      assert_received {:origin_hit, "/page", _}

      assert {:ok, %{status: 200}} = Pleroma.HTTP.get(url)
      assert_received {:origin_hit, "/page", _}

      # A new connection looks the name up again and is refused.
      for {_, worker, _, _} <-
            DynamicSupervisor.which_children(Pleroma.Gun.ConnectionPool.WorkerSupervisor),
          do:
            DynamicSupervisor.terminate_child(
              Pleroma.Gun.ConnectionPool.WorkerSupervisor,
              worker
            )

      assert {:error, {:blocked_destination, :private_address}} = Pleroma.HTTP.get(url)
      refute_received {:origin_hit, _, _}
    end

    # F14. A guarded request cannot borrow an exempt connection.
    test "a guarded request refuses an origin with a pooled allow_private connection", %{
      base: base
    } do
      url = base <> "/page"

      assert {:ok, %{status: 200}} = Pleroma.HTTP.get(url, [], allow_private: true)
      assert_received {:origin_hit, "/page", _}

      assert {:error, {:blocked_destination, :private_address}} = Pleroma.HTTP.get(url)
      refute_received {:origin_hit, "/page", _}
    end

    # F14. A pool checkout uses the current guard policy.
    test "a guarded request refuses an origin after an allowlist entry is removed", %{base: base} do
      clear_config([Guard, :allow], [base])
      url = base <> "/page"

      assert {:ok, %{status: 200}} = Pleroma.HTTP.get(url)
      assert_received {:origin_hit, "/page", _}

      clear_config([Guard, :allow], [])

      assert {:error, {:blocked_destination, :private_address}} = Pleroma.HTTP.get(url)
      refute_received {:origin_hit, "/page", _}
    end

    test "allow_private: true reaches a configured internal endpoint", %{base: base} do
      assert {:ok, %{status: 200}} = Pleroma.HTTP.get(base <> "/", [], allow_private: true)
    end

    test "allow_private: true follows a redirect on the same origin", %{base: base} do
      assert {:ok, %{status: 200}} =
               Pleroma.HTTP.get(base <> to(base <> "/same"), [], allow_private: true)

      assert_received {:origin_hit, "/same", _}
    end

    test "the Hackney reverse proxy does not carry allow_private to another origin", %{
      base: base,
      named: named
    } do
      assert {:error, {:blocked_destination, :private_address}} =
               Pleroma.ReverseProxy.Client.Hackney.request(
                 :get,
                 base <> to(named <> "/other"),
                 [],
                 "",
                 allow_private: true
               )

      refute_received {:origin_hit, "/other", _}
    end

    test "allow_private: true does not carry to a redirect onto another origin", %{
      base: base,
      named: named
    } do
      assert {:error, {:blocked_destination, :private_address}} =
               Pleroma.HTTP.get(base <> to(named <> "/other"), [], allow_private: true)

      refute_received {:origin_hit, "/other", _}
    end

    test "a blocked fetch emits telemetry", %{base: base} do
      test = self()
      handler = "guard-blocked-#{inspect(test)}"

      :ok =
        :telemetry.attach(
          handler,
          [:pleroma, :http, :guard, :blocked],
          fn _event, measurements, meta, _ -> send(test, {:blocked, measurements, meta}) end,
          nil
        )

      on_exit(fn -> :telemetry.detach(handler) end)
      Pleroma.HTTP.get(base <> "/x")

      assert_received {:blocked, %{count: 1}, %{host: "127.0.0.1", reason: :private_address}}
    end
  end

  test "FFmpeg reads self-contained media through the pipe protocol" do
    assert [
             "ffmpeg",
             "-protocol_whitelist",
             "pipe",
             "-format_whitelist",
             formats,
             "-i",
             "pipe:0" | _
           ] =
             MediaHelper.framegrab_argv("ffmpeg")

    formats = String.split(formats, ",")
    assert "h264" in formats
    assert "hevc" in formats
    refute Enum.any?(["dash", "hls", "applehttp", "concat"], &(&1 in formats))
  end

  test "mix pleroma.emoji reads an emoji manifest from a configured internal URL", %{base: base} do
    Mix.shell(Mix.Shell.Process)
    on_exit(fn -> Mix.shell(Mix.Shell.IO) end)

    Mix.Tasks.Pleroma.Emoji.run(["ls-packs", "--manifest", base <> "/manifest.json"])
    assert_received {:origin_hit, "/manifest.json", _}
  end

  test "mix pleroma.emoji get-packs checks the URLs inside an internal manifest", %{base: base} do
    on_exit(fn -> File.rm_rf!("test/instance_static/emoji/finmoji") end)

    run = fn ->
      Mix.Tasks.Pleroma.Emoji.run([
        "get-packs",
        "finmoji",
        "--manifest",
        base <> "/emoji/manifest.json"
      ])
    end

    catch_error(ExUnit.CaptureIO.capture_io(run))
    refute_received {:origin_hit, "/emoji/pack.zip", _}

    # An internal mirror is listed in the guard's allowlist.
    clear_config([Guard, :allow], [base])

    output = ExUnit.CaptureIO.capture_io(run)

    assert output =~ "Writing pack.json for"
    assert_received {:origin_hit, "/emoji/pack.zip", _}
    assert_received {:origin_hit, "/emoji/files.json", _}
  end

  test "the rich-media card fetch refuses a private address and a redirect to one", %{
    base: base,
    port: port
  } do
    assert {:error, _} = RichMedia.rich_media_get(base <> "/")
    refute_received {:origin_hit, _, _}

    clear_config([Guard, :allow], [base])
    assert {:error, _} = RichMedia.rich_media_get(base <> to("http://127.0.0.2:#{port}/"))
    refute_received {:origin_hit, "/", _}
  end

  test "the media proxy refuses a remote attachment on a private address", %{
    conn: conn,
    base: base
  } do
    stub_with(Pleroma.UnstubbedConfigMock, Pleroma.Test.StaticConfig)
    clear_config([:media_proxy, :enabled], true)
    clear_config([:media_proxy, :base_url], nil)

    %URI{path: path} = URI.parse(MediaProxy.url(base <> "/img.png"))
    conn = get(conn, "/" <> String.trim_leading(path, "/"))

    refute conn.status == 200
    refute conn.resp_body =~ @secret
    refute_received {:origin_hit, _, _}
  end

  test "the upload proxy fetches an allowed fixed-host IPFS gateway", %{base: base} do
    config = Pleroma.UnstubbedConfigMock
    stub_with(config, Pleroma.Test.StaticConfig)

    stub(config, :get, fn
      [Pleroma.Upload, :uploader] -> Pleroma.Uploaders.IPFS
      [Pleroma.Uploaders.IPFS, :get_gateway_url] -> base <> "/ipfs/{CID}"
      key -> Pleroma.Test.StaticConfig.get(key)
    end)

    clear_config([Pleroma.Upload, :uploader], Pleroma.Uploaders.IPFS)
    clear_config([Pleroma.Upload, :proxy_remote], true)
    clear_config([Pleroma.Upload, :base_url], nil)

    assert {:error, {:blocked_destination, :private_address}} =
             Guard.check_url(base <> "/ipfs/fixture")

    clear_config([Guard, :allow], [base])

    conn = UploadedMedia.call(Plug.Test.conn(:get, "/media/fixture"), UploadedMedia.init([]))

    assert conn.status == 200
    assert conn.resp_body =~ @secret
    assert_received {:origin_hit, "/ipfs/fixture", _}
  end

  test "the image preview refuses a private address", %{base: base} do
    assert {:error, _} =
             MediaHelper.image_resize(base <> "/img.png", %{max_width: 10, max_height: 10})

    refute_received {:origin_hit, _, _}
  end

  test "the ActivityPub object fetcher refuses a private address", %{base: base} do
    assert {:error, _} = Fetcher.fetch_and_contain_remote_object_from_id(base <> "/obj")
    refute_received {:origin_hit, _, _}
  end

  test "WebFinger refuses a host on a private address", %{port: port} do
    assert {:error, {:blocked_destination, :private_address}} =
             Pleroma.Web.WebFinger.finger("secret@127.0.0.1:#{port}")
  end

  test "the instance favicon scrape refuses a private address", %{base: base} do
    assert nil == Instance.get_or_update_favicon(URI.parse(base))
    refute_received {:origin_hit, _, _}
  end

  test "a delivery to a private inbox is retried, not cancelled", %{base: base} do
    activity = insert(:note_activity)

    assert {:error, {:error, {:blocked_destination, :private_address}}} =
             Publisher.prepare_one(%{inbox: base <> "/inbox", activity_id: activity.id})
             |> Publisher.publish_one()

    refute_received {:origin_hit, _, _}
  end

  test "rel=me verification refuses a private address", %{base: base} do
    assert {:error, _} = Pleroma.Web.RelMe.parse(base <> "/relme")
    refute_received {:origin_hit, _, _}
  end

  test "a web push to a private endpoint is refused", %{base: base} do
    assert {:error, {:blocked_destination, :private_address}} =
             Pleroma.HTTP.WebPush.post(base <> "/push", "payload", %{}, [])

    refute_received {:origin_hit, _, _}
  end
end
