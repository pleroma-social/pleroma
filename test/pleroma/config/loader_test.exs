# Pleroma: A lightweight social networking server
# Copyright © 2017-2022 Pleroma Authors <https://pleroma.social/>
# SPDX-License-Identifier: AGPL-3.0-only

defmodule Pleroma.Config.LoaderTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureIO
  import ExUnit.CaptureLog

  alias Pleroma.Config.Loader

  test "read/1" do
    config = Loader.read("test/fixtures/config/temp.secret.exs")
    assert config[:pleroma][:first_setting][:key] == "value"
    assert config[:pleroma][:first_setting][:key2] == [Pleroma.Repo]
  end

  test "the default uncompressed emoji ZIP limit is 512 MB" do
    assert Loader.default_config()[:pleroma][:emoji][:download_max_uncompressed_size] ==
             512 * 1024 * 1024
  end

  test "filter_group/2" do
    assert Loader.filter_group(:pleroma,
             pleroma: [
               {Pleroma.Repo, [a: 1, b: 2]},
               {Pleroma.Upload, [a: 1, b: 2]},
               {Pleroma.Web.Endpoint, []},
               env: :test,
               configurable_from_database: true,
               database: []
             ]
           ) == [{Pleroma.Upload, [a: 1, b: 2]}]
  end

  describe "public defaults" do
    @tree "test/fixtures/config/public_defaults/config.exs"

    test "read/1 reads a secret file imported by an env file" do
      config = Loader.read(@tree)
      assert config[:pleroma][:instance][:name] == "SENTINEL-INSTANCE-NAME"
      assert config[:pleroma][Pleroma.Emails.Mailer][:password] == "SENTINEL-MAILER-PASSWORD"
      assert config[:pleroma][:sentinel_undescribed][:token] == "SENTINEL-UNDESCRIBED-TOKEN"
      assert config[:pleroma][Pleroma.PromEx][:grafana][:auth_token] == "SENTINEL-GRAFANA-TOKEN"
    end

    test "a key the secret file overrides shows its public default" do
      config = Loader.public_default_config(@tree)

      assert config[:pleroma][:instance][:name] == "public name"
      assert config[:pleroma][:instance][:limit] == 5000
      assert config[:pleroma][:instance][:registrations_open] == false
      assert config[:pleroma][Pleroma.Emails.Mailer][:adapter] == Swoosh.Adapters.SMTP
      assert config[:pleroma][Pleroma.Emails.Mailer][:enabled] == false

      refute inspect(config) =~ "SENTINEL"
      assert config[:pleroma][:sentinel_undescribed] == nil
      assert config[:pleroma][Pleroma.Emails.Mailer][:password] == nil
    end

    test "public defaults keep PromEx settings and omit environment-supplied Grafana values" do
      prom_ex = Loader.public_default_config(@tree)[:pleroma][Pleroma.PromEx]

      assert prom_ex[:metrics_server] == [port: 4021, path: "/metrics"]
      assert prom_ex[:grafana] == [folder_name: "BEAM"]
    end

    test "public reads skip missing secret-file warnings" do
      for {env, device} <- [{:prod, :stderr}, {:dev, :stderr}, {:benchmark, :stdio}] do
        output = capture_io(device, fn -> Loader.public_default_config("config/#{env}.exs") end)
        refute output =~ "#{env}.secret.exs"
      end
    end

    test "the skip does not outlive the read, even when the read raises" do
      assert Process.get(:public_default_config_read) == nil
      Loader.public_default_config(@tree)
      assert Process.get(:public_default_config_read) == nil

      assert_raise File.Error, fn ->
        Loader.public_default_config("test/fixtures/config/nope.exs")
      end

      assert Process.get(:public_default_config_read) == nil
    end

    test "the stock config tree reads without a warning" do
      log = capture_log(fn -> assert Loader.public_default_config()[:pleroma][:instance] end)
      refute log =~ "public defaults"
    end

    test "an operator's own import in an env file hides the public defaults" do
      dir = write_tree(~s(import_config "prod.local.exs"))

      File.write!(
        Path.join(dir, "prod.local.exs"),
        ~s(import Config\nconfig :pleroma, :x, k: "LOCAL")
      )

      log = capture_log(fn -> assert Loader.public_default_config(dir <> "/config.exs") == [] end)
      assert log =~ "prod.local.exs"
    end

    test "an env file without the secret guard hides the public defaults" do
      dir = write_tree(~s(import_config "prod.secret.exs"))

      File.write!(
        Path.join(dir, "prod.secret.exs"),
        ~s(import Config\nconfig :pleroma, :x, k: "SECRET")
      )

      log = capture_log(fn -> assert Loader.public_default_config(dir <> "/config.exs") == [] end)
      assert log =~ "prod.secret.exs"
    end

    defp write_tree(prod_body) do
      {:ok, dir} = Pleroma.Utils.tmp_dir("loader_test")
      on_exit(fn -> File.rm_rf!(dir) end)
      File.write!(Path.join(dir, "config.exs"), ~s(import Config\nimport_config "prod.exs"))
      File.write!(Path.join(dir, "prod.exs"), "import Config\n" <> prod_body)
      dir
    end

    test "every secret-file import in config/ is skipped while public defaults are read" do
      # A secret file is the layer being skipped; what it imports is skipped with it.
      offenders =
        for file <- Path.wildcard("config/*.exs"),
            not String.ends_with?(file, ".secret.exs"),
            # Copied into a release as its runtime config; config.exs never imports it.
            file != "config/docker.exs",
            {:ok, ast} = Code.string_to_quoted(File.read!(file)),
            line <- unguarded_secret_imports(ast, false, []) do
          "#{file}:#{line}"
        end

      assert offenders == []
    end

    @guard "!Process.get(:public_default_config_read)"

    defp unguarded_secret_imports({:if, _, [condition, branches]}, guarded?, acc)
         when is_list(branches) do
      guard? = guarded? or Macro.to_string(condition) =~ @guard

      acc = unguarded_secret_imports(condition, guarded?, acc)
      acc = unguarded_secret_imports(Keyword.get(branches, :do), guard?, acc)
      unguarded_secret_imports(Keyword.get(branches, :else), guarded?, acc)
    end

    defp unguarded_secret_imports({:import_config, meta, [path | _]}, guarded?, acc)
         when is_binary(path) do
      if not guarded? and (path =~ "secret" or Path.type(path) == :absolute),
        do: [meta[:line] | acc],
        else: acc
    end

    defp unguarded_secret_imports({form, _meta, args}, guarded?, acc) when is_list(args),
      do: Enum.reduce([form | args], acc, &unguarded_secret_imports(&1, guarded?, &2))

    defp unguarded_secret_imports({left, right}, guarded?, acc),
      do: Enum.reduce([left, right], acc, &unguarded_secret_imports(&1, guarded?, &2))

    defp unguarded_secret_imports(list, guarded?, acc) when is_list(list),
      do: Enum.reduce(list, acc, &unguarded_secret_imports(&1, guarded?, &2))

    defp unguarded_secret_imports(_other, _guarded?, acc), do: acc
  end
end
