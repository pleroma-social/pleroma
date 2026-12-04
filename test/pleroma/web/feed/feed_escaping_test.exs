# Pleroma: A lightweight social networking server
# Copyright © 2017-2026 Pleroma Authors <https://pleroma.social/>
# SPDX-License-Identifier: AGPL-3.0-only

# Feed templates render through the non-escaping EEx engine: hostile values must come out as
# well-formed XML that keeps the literal text.
defmodule Pleroma.Web.Feed.FeedEscapingTest do
  use Pleroma.Web.ConnCase

  import Pleroma.Factory
  import SweetXml

  alias Pleroma.Web.CommonAPI

  @hostile_href ~s(https://remote.test/v.mp4?a=1&b="2"'<x>)

  setup do: clear_config([:feed])

  describe "hostile values" do
    setup do
      user = insert(:user, name: ~s(<i>Evil</i> & "co"))

      {:ok, activity} =
        CommonAPI.post(user, %{
          status: "body ]]><injected/> cdata-end #hostiletag",
          spoiler_text: "</summary><injected/>"
        })

      object = Pleroma.Object.normalize(activity, fetch: false)

      # RSS emits an enclosure only for an attachment with a known size
      # (upstream, RSS 2.0 `length`).
      attachment = %{
        "url" => [
          %{"href" => @hostile_href, "mediaType" => "video/mp4", "type" => "Link", "size" => 1234}
        ]
      }

      object
      |> Ecto.Changeset.change(data: Map.put(object.data, "attachment", [attachment]))
      |> Pleroma.Repo.update!()

      %{user: user}
    end

    test "tag Atom feed stays well-formed and keeps the literal text", %{conn: conn} do
      xml =
        conn
        |> get("/tags/hostiletag.atom")
        |> response(200)
        |> parse()

      assert xpath(xml, ~x"//feed/entry/summary/text()"s) == "</summary><injected/>"

      assert xpath(xml, ~x"//feed/entry/author/poco:displayName/text()"s) ==
               ~s(<i>Evil</i> & "co")

      assert xpath(xml, ~x"//injected"l) == []
    end

    test "tag RSS feed stays well-formed", %{conn: conn} do
      xml =
        conn
        |> get("/tags/hostiletag.rss")
        |> response(200)
        |> parse()

      assert xpath(xml, ~x"//injected"l) == []
      assert xpath(xml, ~x"//channel/title/text()"s) == "#hostiletag"
      # rss_content_encoded sits inside CDATA: a literal "]]>" in a post must not end it.
      assert xpath(xml, ~x"//item/content:encoded/text()"s) =~ "cdata-end"
      assert xpath(xml, ~x"//item/enclosure/@url"s) == @hostile_href
    end

    test "a tag taken from the request path is escaped", %{conn: conn} do
      for format <- ["atom", "rss"] do
        body = conn |> get("/tags/a%3Cb%3E%26.#{format}") |> response(200)
        xml = parse(body)
        assert xpath(xml, ~x"//title/text()"s) == "#a<b>&"
      end
    end

    test "user Atom and RSS feeds keep the display name literal", %{conn: conn, user: user} do
      for format <- ["atom", "rss"] do
        xml =
          conn
          |> get("/users/#{user.nickname}/feed.#{format}")
          |> response(200)
          |> parse()

        assert xpath(xml, ~x"//poco:displayName/text()"s) == ~s(<i>Evil</i> & "co")
        assert xpath(xml, ~x"//injected"l) == []
      end
    end
  end
end
