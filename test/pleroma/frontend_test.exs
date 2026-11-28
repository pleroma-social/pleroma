# Pleroma: A lightweight social networking server
# Copyright © 2017-2022 Pleroma Authors <https://pleroma.social/>
# SPDX-License-Identifier: AGPL-3.0-only

defmodule Pleroma.FrontendTest do
  use Pleroma.DataCase
  alias Pleroma.Frontend

  import ExUnit.CaptureLog

  @dir "test/frontend_static_test"

  setup do
    Pleroma.Backports.mkdir_p!(@dir)
    clear_config([:instance, :static_dir], @dir)

    on_exit(fn ->
      File.rm_rf(@dir)
    end)
  end

  test "admin-fe uses package builds" do
    assert Pleroma.Config.get([:frontends, :available, "admin-fe", "build_url"]) ==
             "https://git.pleroma.social/api/packages/pleroma/generic/admin-fe-builds/${ref}/latest.zip"
  end

  test "it downloads and unzips a known frontend" do
    clear_config([:frontends, :available], %{
      "pleroma" => %{
        "ref" => "fantasy",
        "name" => "pleroma",
        "build_url" => "http://gensokyo.2hu/builds/${ref}"
      }
    })

    Tesla.Mock.mock(fn %{url: "http://gensokyo.2hu/builds/fantasy"} ->
      %Tesla.Env{status: 200, body: File.read!("test/fixtures/tesla_mock/frontend_dist.zip")}
    end)

    Frontend.install("pleroma")

    assert File.exists?(Path.join([@dir, "frontends", "pleroma", "fantasy", "test.txt"]))
  end

  # F8. An administrator's build URL can point to an internal server.
  test "downloads an admin-supplied build with the private-destination exemption" do
    url = "http://127.0.0.1:9999/frontend.zip"

    Tesla.Mock.mock(fn %{method: :get, url: ^url, opts: opts} ->
      assert opts[:adapter][:guard_policy] == {:exempt, {"http", "127.0.0.1", 9999}}
      %Tesla.Env{status: 200, body: File.read!("test/fixtures/tesla_mock/frontend.zip")}
    end)

    assert :ok = Frontend.install("internal", ref: "test", build_url: url, build_dir: "")
    assert File.exists?(Path.join([@dir, "frontends", "internal", "test", "test.txt"]))
  end

  test "it also works given a file" do
    clear_config([:frontends, :available], %{
      "pleroma" => %{
        "ref" => "fantasy",
        "name" => "pleroma",
        "build_dir" => ""
      }
    })

    folder = Path.join([@dir, "frontends", "pleroma", "fantasy"])
    previously_existing = Path.join([folder, "temp"])
    Pleroma.Backports.mkdir_p!(folder)
    File.write!(previously_existing, "yey")
    assert File.exists?(previously_existing)

    Frontend.install("pleroma", file: "test/fixtures/tesla_mock/frontend.zip")

    assert File.exists?(Path.join([folder, "test.txt"]))
    refute File.exists?(previously_existing)
  end

  test "refuses a build that unpacks to more than the configured size" do
    clear_config([:frontends, :max_uncompressed_size], 4)

    assert {:error, _} =
             Frontend.install("pleroma",
               ref: "fantasy",
               build_dir: "",
               file: "test/fixtures/tesla_mock/frontend.zip"
             )

    refute File.exists?(Path.join([@dir, "frontends", "pleroma", "fantasy"]))
  end

  test "it downloads and unzips unknown frontends" do
    Tesla.Mock.mock(fn %{url: "http://gensokyo.2hu/madeup.zip"} ->
      %Tesla.Env{status: 200, body: File.read!("test/fixtures/tesla_mock/frontend.zip")}
    end)

    Frontend.install("unknown",
      ref: "baka",
      build_url: "http://gensokyo.2hu/madeup.zip",
      build_dir: ""
    )

    assert File.exists?(Path.join([@dir, "frontends", "unknown", "baka", "test.txt"]))
  end

  test "it works with static dir specified as absolute path" do
    abs_path = Path.absname(@dir <> "_abs")

    Pleroma.Backports.mkdir_p!(abs_path)
    clear_config([:instance, :static_dir], abs_path)

    on_exit(fn ->
      File.rm_rf(abs_path)
    end)

    clear_config([:frontends, :available], %{
      "pleroma" => %{
        "ref" => "fantasy2",
        "name" => "pleroma",
        "build_url" => "http://gensokyo.2hu/builds/${ref}"
      }
    })

    Tesla.Mock.mock(fn %{url: "http://gensokyo.2hu/builds/fantasy2"} ->
      %Tesla.Env{status: 200, body: File.read!("test/fixtures/tesla_mock/frontend_dist.zip")}
    end)

    Frontend.install("pleroma")

    assert File.exists?(Path.join([abs_path, "frontends", "pleroma", "fantasy2", "test.txt"]))
  end

  test "it rejects unsafe frontend name during instalation" do
    clear_config([:frontends, :available], %{
      "../" => %{
        "ref" => "evil",
        "name" => "package",
        "build_url" => "http://example.com/${ref}"
      }
    })

    Tesla.Mock.mock(fn %{url: "http://example.com/evil"} ->
      %Tesla.Env{status: 200, body: File.read!("test/fixtures/tesla_mock/frontend_dist.zip")}
    end)

    log =
      capture_log(fn ->
        assert {:error,
                "Destination test/frontend_static_test/frontends/../evil is not <name>/<ref> inside the frontends directory (no '..', no extra '/', no symlink out)"} =
                 Frontend.install("../")
      end)

    assert log =~
             "Frontend destination test/frontend_static_test/frontends/../evil is not <name>/<ref> inside the frontends directory (no '..', no extra '/', no symlink out)"

    refute File.exists?(Path.join([@dir, "frontends", "test.txt"]))
  end

  test "it rejects unsafe frontend ref during instalation" do
    clear_config([:frontends, :available], %{
      "pleroma" => %{
        "ref" => "../",
        "name" => "evil",
        "build_url" => "http://example.com/evil"
      }
    })

    Tesla.Mock.mock(fn %{url: "http://example.com/evil"} ->
      %Tesla.Env{status: 200, body: File.read!("test/fixtures/tesla_mock/frontend_dist.zip")}
    end)

    log =
      capture_log(fn ->
        assert {:error,
                "Destination test/frontend_static_test/frontends/pleroma/.. is not <name>/<ref> inside the frontends directory (no '..', no extra '/', no symlink out)"} =
                 Frontend.install("pleroma")
      end)

    assert log =~
             "Frontend destination test/frontend_static_test/frontends/pleroma/.. is not <name>/<ref> inside the frontends directory (no '..', no extra '/', no symlink out)"

    refute File.exists?(Path.join([@dir, "frontends", "test.txt"]))
  end

  test "it rejects frontend with 3-directory destination" do
    clear_config([:frontends, :available], %{
      "pleroma" => %{
        "ref" => "evil/frontend",
        "name" => "pleroma",
        "build_url" => "http://example.com/evil"
      }
    })

    Tesla.Mock.mock(fn %{url: "http://example.com/evil"} ->
      %Tesla.Env{status: 200, body: File.read!("test/fixtures/tesla_mock/frontend_dist.zip")}
    end)

    log =
      capture_log(fn ->
        assert {:error,
                "Destination test/frontend_static_test/frontends/pleroma/evil/frontend is not <name>/<ref> inside the frontends directory (no '..', no extra '/', no symlink out)"} =
                 Frontend.install("pleroma")
      end)

    assert log =~
             "Frontend destination test/frontend_static_test/frontends/pleroma/evil/frontend is not <name>/<ref> inside the frontends directory (no '..', no extra '/', no symlink out)"

    refute File.exists?(Path.join([@dir, "frontends", "pleroma", "evil", "frontend", "test.txt"]))
  end

  for build_dir <- ["../../../config", "..", "/etc"] do
    test "it refuses build_dir #{build_dir} outside the downloaded build" do
      File.write!(Path.join(@dir, "secret.txt"), "s3cret")

      Tesla.Mock.mock(fn %{url: "http://example.com/build"} ->
        %Tesla.Env{status: 200, body: File.read!("test/fixtures/tesla_mock/frontend_dist.zip")}
      end)

      capture_log(fn ->
        assert {:error, "Build directory " <> _} =
                 Frontend.install("pleroma",
                   ref: "x",
                   build_url: "http://example.com/build",
                   build_dir: unquote(build_dir)
                 )
      end)

      refute File.exists?(Path.join([@dir, "frontends", "pleroma", "x"]))
    end
  end
end
