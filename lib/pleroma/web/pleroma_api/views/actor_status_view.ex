# Pleroma: A lightweight social networking server
# Copyright © 2017-2026 Pleroma Authors <https://pleroma.social/>
# SPDX-License-Identifier: AGPL-3.0-only

defmodule Pleroma.Web.PleromaAPI.ActorStatusView do
  use Pleroma.Web, :view

  require Pleroma.Constants

  alias Pleroma.Activity
  alias Pleroma.Object
  alias Pleroma.User
  alias Pleroma.Web.CommonAPI
  alias Pleroma.Web.MastodonAPI.AccountView
  alias Pleroma.Web.MastodonAPI.StatusView

  @empty_show_render %{content: "", raw_content: "", emojis: []}

  def render("index.json", %{activity: %Activity{} = activity} = opts) do
    user = CommonAPI.get_user(activity.data["actor"])

    %{
      id: activity.id,
      account: AccountView.render("show.json", %{user: user, for: opts[:for]}),
      actor_status: render("show.json", %{activity: activity})
    }
  end

  def render("show.json", %{activity: %Activity{data: %{"type" => "Create"}} = activity} = opts) do
    object = Object.normalize(activity, fetch: false)
    do_render("show.json", object, opts)
  end

  def render("show.json", %{object: %Object{data: %{"type" => "ActorStatus"}} = object} = opts) do
    do_render("show.json", object, opts)
  end

  def render("show.json", %{activity: %Activity{data: %{"type" => "Delete"}}}),
    do: @empty_show_render

  def render("show.json", %{activity: nil}), do: @empty_show_render
  def render("show.json", %{object: %Object{}}), do: @empty_show_render
  def render("show.json", %{object: nil}), do: @empty_show_render

  defp do_render("show.json", object, opts) do
    content =
      object.data["content"] ||
        ""
        # Use Object id for caching since the user DB column stores a reference
        # to the Object for MastoAPI AccountView, instead of an Activity
        |> Activity.HTML.get_cached_stripped_html_for_activity(
          object,
          "pleromaapi:actor_status_raw_content"
        )

    raw_content =
      object.data["content"] ||
        ""
        # Use Object id for caching since the user DB column stores a reference
        # to the Object for MastoAPI AccountView, instead of an Activity
        |> Activity.HTML.get_cached_scrubbed_html_for_activity(
          User.html_filter_policy(opts[:for]),
          object,
          "pleromaapi:actor_status_raw_content"
        )

    %{
      content: content,
      raw_content: raw_content,
      emojis: StatusView.build_emojis(object.data["emoji"])
    }
  end
end
