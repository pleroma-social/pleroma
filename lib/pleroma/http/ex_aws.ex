# Pleroma: A lightweight social networking server
# Copyright © 2017-2022 Pleroma Authors <https://pleroma.social/>
# SPDX-License-Identifier: AGPL-3.0-only

defmodule Pleroma.HTTP.ExAws do
  @moduledoc false

  @behaviour ExAws.Request.HttpClient

  alias Pleroma.HTTP

  @impl true
  def request(method, url, body \\ "", headers \\ [], http_opts \\ []) do
    # ExAws builds its URLs from admin config (S3/R2, SES).
    http_opts =
      http_opts
      |> Keyword.put_new(:pool, :upload)
      |> Keyword.put(:allow_private, true)

    case HTTP.request(method, url, body, headers, http_opts) do
      {:ok, env} ->
        {:ok, %{status_code: env.status, headers: env.headers, body: env.body}}

      {:error, reason} ->
        {:error, %{reason: reason}}
    end
  end
end
