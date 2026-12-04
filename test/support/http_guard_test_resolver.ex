# Pleroma: A lightweight social networking server
# Copyright © 2017-2022 Pleroma Authors <https://pleroma.social/>
# SPDX-License-Identifier: AGPL-3.0-only

defmodule Pleroma.HTTP.Guard.TestResolver do
  @moduledoc """
  The guard's resolver in tests (set at compile time in config/test.exs). Delegates to the
  module a test puts in `[Pleroma.HTTP.Guard.TestResolver, :delegate]`.
  """

  def getaddrs(host) do
    Pleroma.Config.get([__MODULE__, :delegate], Pleroma.HTTP.Guard.InetResolver).getaddrs(host)
  end
end
