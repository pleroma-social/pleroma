# Pleroma: A lightweight social networking server
# Copyright © 2017-2022 Pleroma Authors <https://pleroma.social/>
# SPDX-License-Identifier: AGPL-3.0-only

defmodule Pleroma.Tesla.Middleware.Guard do
  @moduledoc """
  Applies `Pleroma.HTTP.Guard` on every hop (it sits after FollowRedirects) for
  the adapters that resolve names themselves (Hackney, Finch). Both families are checked, but
  neither adapter pins its connection to the checked address. Hackney's pool can also reuse
  a socket that an exempt request opened to the same host.
  """

  @behaviour Tesla.Middleware

  alias Pleroma.HTTP.Guard

  @impl Tesla.Middleware
  def call(%Tesla.Env{opts: opts} = env, next, options) do
    adapter_opts = Keyword.delete(opts[:adapter] || [], :guard_policy)
    env = %{env | opts: Keyword.put(opts, :adapter, adapter_opts)}

    guard? = match?({:guarded, _}, Guard.hop_policy(opts[:guard_policy], env.url))

    with :ok <- if(guard?, do: check_destination(env.url, adapter_opts, options), else: :ok) do
      Tesla.run(env, next)
    end
  end

  defp check_destination(url, opts, proxy: :hackney),
    do: Pleroma.HTTP.AdapterHelper.Hackney.check_destination(url, opts)

  defp check_destination(url, _opts, _options), do: Guard.check_url(url)
end
