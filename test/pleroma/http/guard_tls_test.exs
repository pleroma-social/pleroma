# A guarded HTTPS connection is opened to an address, so TLS must still
# name and verify the URL's host. Needs the public internet: `mix test --only federated <file>`.
defmodule Pleroma.HTTP.GuardTlsTest do
  use Pleroma.DataCase, async: false

  alias Pleroma.HTTP.Guard

  @moduletag :federated

  defmodule Resolver do
    def getaddrs(host) do
      case :persistent_term.get({__MODULE__, :answers}, %{}) |> Map.get(to_string(host)) do
        nil -> Guard.InetResolver.getaddrs(host)
        answer -> {:ok, answer}
      end
    end
  end

  setup do
    clear_config([Pleroma.Gun], Pleroma.Gun.API)
    clear_config([Guard.TestResolver, :delegate], Resolver)

    adapter = Application.get_env(:tesla, :adapter)
    Application.put_env(:tesla, :adapter, Tesla.Adapter.Gun)
    on_exit(fn -> Application.put_env(:tesla, :adapter, adapter) end)
    on_exit(fn -> :persistent_term.erase({Resolver, :answers}) end)
    :ok
  end

  test "a pinned HTTPS fetch verifies the certificate and sends the host" do
    assert {:ok, %{status: 200, body: body}} = Pleroma.HTTP.get("https://example.com/")
    assert body =~ "Example Domain"
  end

  test "an HTTP/2 server gets the URL's host as :authority" do
    assert {:ok, %{status: status}} = Pleroma.HTTP.get("https://www.google.com/robots.txt")
    assert status == 200
  end

  test "the certificate is checked against the URL's host, not the address connected to" do
    {:ok, [ip | _]} = Guard.InetResolver.getaddrs(~c"example.com")
    :persistent_term.put({Resolver, :answers}, %{"not-example.invalid" => [ip]})

    assert {:error, _} = Pleroma.HTTP.get("https://not-example.invalid/")
  end
end
