# Pleroma: A lightweight social networking server
# Copyright © 2017-2026 Pleroma Authors <https://pleroma.social/>
# SPDX-License-Identifier: AGPL-3.0-only

defmodule Pleroma.Web.EmbedControllerTest do
  use Pleroma.Web.ConnCase, async: true

  alias Pleroma.Web.CommonAPI

  import Pleroma.Factory

  test "renders a public post", %{conn: conn} do
    user = insert(:user)
    {:ok, activity} = CommonAPI.post(user, %{status: "meow :3"})

    assert conn
           |> get("/embed/#{activity.id}")
           |> html_response(200) =~ "meow :3"
  end

  test "escapes the content warning", %{conn: conn} do
    user = insert(:user)

    {:ok, activity} =
      CommonAPI.post(user, %{status: "meow :3", spoiler_text: ~s[<script>alert('xss')</script>]})

    html =
      conn
      |> get("/embed/#{activity.id}")
      |> html_response(200)

    assert html =~ "&lt;script&gt;alert(&#39;xss&#39;)&lt;/script&gt;"
    refute html =~ ~s(<script>alert)
  end
end
