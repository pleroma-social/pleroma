# Pleroma: A lightweight social networking server
# Copyright © 2017-2022 Pleroma Authors <https://pleroma.social/>
# SPDX-License-Identifier: AGPL-3.0-only

defmodule Pleroma.Config.Loader do
  # These modules are only being used as keys here (for equality check),
  # so it's okay to use `Module.concat/1` to have the compiler ignore them.
  @reject_keys [
    Module.concat(["Pleroma.Repo"]),
    Module.concat(["Pleroma.Web.Endpoint"]),
    :env,
    :configurable_from_database,
    :database,
    :swarm
  ]

  @reject_groups [
    :postgrex,
    :tesla
  ]

  # config.exs imports exactly one of these; anything else came from the operator.
  @env_files ~w(dev.exs test.exs prod.exs benchmark.exs)

  @reader Config.Reader

  require Logger

  @spec read(Path.t()) :: keyword()
  def read(path), do: @reader.read!(path)

  @spec merge(keyword(), keyword()) :: keyword()
  def merge(c1, c2), do: @reader.merge(c1, c2)

  @spec default_config() :: keyword()
  def default_config do
    "config/config.exs"
    |> read()
    |> filter()
  end

  # The process flag skips secret-file imports for the admin API's defaults.
  @spec public_default_config() :: keyword()
  @spec public_default_config(Path.t()) :: keyword()
  def public_default_config(path \\ "config/config.exs") do
    unset = make_ref()
    previous = Process.get(:public_default_config_read, unset)
    Process.put(:public_default_config_read, true)

    try do
      {configs, imports} = @reader.read_imports!(path)

      case imports -- expected_imports(path) do
        [] ->
          configs |> filter() |> reject_env_supplied()

        unexpected ->
          Logger.warning(
            "Admin config API: no public defaults, the config tree imports unexpected " <>
              "files: #{Enum.join(unexpected, ", ")}. Wrap their import_config in " <>
              "`if !Process.get(:public_default_config_read)`, as config/prod.exs does."
          )

          []
      end
    after
      if previous == unset do
        Process.delete(:public_default_config_read)
      else
        Process.put(:public_default_config_read, previous)
      end
    end
  end

  defp expected_imports(path) do
    path = Path.expand(path)
    [path | Enum.map(@env_files, &Path.join(Path.dirname(path), &1))]
  end

  # config.exs reads GRAFANA_HOST and GRAFANA_TOKEN at build time.
  defp reject_env_supplied(configs) do
    grafana_path = [:pleroma, Module.concat(["Pleroma.PromEx"]), :grafana]

    case get_in(configs, grafana_path) do
      options when is_list(options) ->
        put_in(configs, grafana_path, Keyword.drop(options, [:host, :auth_token]))

      _ ->
        configs
    end
  end

  defp filter(configs) do
    configs
    |> Keyword.keys()
    |> Enum.reduce([], &Keyword.put(&2, &1, filter_group(&1, configs)))
  end

  @spec filter_group(atom(), keyword()) :: keyword()
  def filter_group(group, configs) do
    Enum.reject(configs[group], fn {key, _v} ->
      key in @reject_keys or group in @reject_groups or
        (group == :phoenix and key == :serve_endpoints)
    end)
  end
end
