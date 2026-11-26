# Pleroma: A lightweight social networking server
# Copyright © 2017-2022 Pleroma Authors <https://pleroma.social/>
# SPDX-License-Identifier: AGPL-3.0-only

defmodule Pleroma.Config.Holder do
  @config Pleroma.Config.Loader.default_config()
  @public_config Pleroma.Config.Loader.public_default_config()

  @spec save_default() :: :ok
  def save_default do
    {default_config, public_default_config} =
      if System.get_env("RELEASE_NAME") do
        defaults = release_defaults()

        {Pleroma.Config.Loader.merge(@config, defaults),
         Pleroma.Config.Loader.merge(@public_config, defaults)}
      else
        {@config, @public_config}
      end

    Pleroma.Config.put(:default_config, default_config)

    Pleroma.Config.put(:public_default_config, public_default_config)
  end

  @spec public_default_config() :: keyword()
  def public_default_config, do: Pleroma.Config.get(:public_default_config)

  @spec default_config() :: keyword()
  def default_config, do: get_default()

  @spec default_config(atom()) :: keyword()
  def default_config(group), do: Keyword.get(get_default(), group)

  @spec default_config(atom(), atom()) :: keyword()
  def default_config(group, key), do: get_in(get_default(), [group, key])

  defp get_default, do: Pleroma.Config.get(:default_config)

  @spec release_defaults() :: keyword()
  def release_defaults do
    [
      pleroma: [
        {:instance, [static_dir: "/var/lib/pleroma/static"]},
        {Pleroma.Uploaders.Local, [uploads: "/var/lib/pleroma/uploads"]},
        {:modules, [runtime_dir: "/var/lib/pleroma/modules"]},
        {:release, true}
      ]
    ]
  end
end
