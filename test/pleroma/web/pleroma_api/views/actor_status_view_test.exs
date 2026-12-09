# Pleroma: A lightweight social networking server
# Copyright © 2017-2026 Pleroma Authors <https://pleroma.social/>
# SPDX-License-Identifier: AGPL-3.0-only

defmodule Pleroma.Web.PleromaAPI.ActorStatusViewTest do
  use Pleroma.DataCase, async: true

  alias Pleroma.Object
  alias Pleroma.Web.CommonAPI
  alias Pleroma.Web.PleromaAPI.ActorStatusView

  import Pleroma.Factory

  describe "index.json" do
    test "successfully renders a Create activity with Actor Status" do
      activity = insert(:actor_status_activity)
      object = Object.normalize(activity, fetch: false)

      status = ActorStatusView.render("index.json", activity: activity)

      assert status.actor_status.content == object.data["content"]
      assert status.actor_status.raw_content == object.data["content"]
      assert status.actor_status.emojis == []
    end

    test "successfully renders a Delete activity for Actor Status" do
      user = insert(:user)
      {:ok, _create_activity} = CommonAPI.actor_status(user, %{content: "Delet this!"})
      {:ok, delete_activity} = CommonAPI.delete_actor_status(user)

      status = ActorStatusView.render("index.json", activity: delete_activity)

      assert status.actor_status.content == ""
      assert status.actor_status.raw_content == ""
      assert status.actor_status.emojis == []
      assert status.account.pleroma.actor_status.content == ""
      assert status.account.pleroma.actor_status.raw_content == ""
      assert status.account.pleroma.actor_status.emojis == []
    end

    test "successfully renders a Create activity with emojis" do
      user = insert(:user)
      content = "A post with :firefox: :blank:"

      {:ok, activity} = CommonAPI.actor_status(user, %{content: content})

      status = ActorStatusView.render("index.json", activity: activity)
      status_content = status.actor_status.content
      status_raw_content = status.actor_status.raw_content
      status_emojis = status.actor_status.emojis
      acc_status_content = status.account.pleroma.actor_status.content
      acc_status_raw_content = status.account.pleroma.actor_status.raw_content
      acc_status_emojis = status.account.pleroma.actor_status.emojis

      assert status_content == content
      assert status_raw_content == content
      assert acc_status_content == content
      assert acc_status_raw_content == content

      for emoji <- ["firefox", "blank"] do
        assert Enum.any?(status_emojis, fn %{shortcode: shortcode} -> shortcode == emoji end)
      end

      for emoji <- ["firefox", "blank"] do
        assert Enum.any?(acc_status_emojis, fn %{shortcode: shortcode} -> shortcode == emoji end)
      end
    end

    test "scrubs/strips output" do
      user = insert(:user)

      content = """
      A post with :firefox: and :blank:

      and newlines
      """

      # User input gets trimmed in ActivityDraft
      expected_content = String.trim(content)
      expected_raw_content = "A post with :firefox: and :blank:<br><br>and newlines"

      {:ok, activity} = CommonAPI.actor_status(user, %{content: content})

      status = ActorStatusView.render("index.json", activity: activity)
      status_content = status.actor_status.content
      status_raw_content = status.actor_status.raw_content
      status_emojis = status.actor_status.emojis
      acc_status_content = status.account.pleroma.actor_status.content
      acc_status_raw_content = status.account.pleroma.actor_status.raw_content
      acc_status_emojis = status.account.pleroma.actor_status.emojis

      assert status_content == expected_content
      assert status_raw_content == expected_raw_content
      assert acc_status_content == expected_content
      assert acc_status_raw_content == expected_raw_content

      for emoji <- ["firefox", "blank"] do
        assert Enum.any?(status_emojis, fn %{shortcode: shortcode} ->
                 shortcode == emoji
               end)
      end

      for emoji <- ["firefox", "blank"] do
        assert Enum.any?(acc_status_emojis, fn %{shortcode: shortcode} ->
                 shortcode == emoji
               end)
      end
    end
  end

  describe "show.json" do
    test "successfully renders a Create activity with Actor Status" do
      activity = insert(:actor_status_activity)
      object = Object.normalize(activity, fetch: false)

      status = ActorStatusView.render("show.json", activity: activity)

      assert status.content == object.data["content"]
      assert status.raw_content == object.data["content"]
      assert status.emojis == []
    end

    test "successfully renders a Create activity with emojis" do
      user = insert(:user)
      content = "A post with :firefox: :blank:"
      {:ok, activity} = CommonAPI.actor_status(user, %{content: content})

      status = ActorStatusView.render("show.json", activity: activity)
      status_content = status.content
      status_raw_content = status.raw_content
      status_emojis = status.emojis

      assert status_content == content
      assert status_raw_content == content

      for emoji <- ["firefox", "blank"] do
        assert Enum.any?(status_emojis, fn %{shortcode: shortcode} -> shortcode == emoji end)
      end
    end

    test "successfully renders a Delete activity for Actor Status" do
      user = insert(:user)
      {:ok, _create_activity} = CommonAPI.actor_status(user, %{content: "Delet this!"})
      {:ok, delete_activity} = CommonAPI.delete_actor_status(user)

      status = ActorStatusView.render("show.json", activity: delete_activity)

      assert status.content == ""
      assert status.raw_content == ""
      assert status.emojis == []
    end

    test "scrubs/strips output" do
      user = insert(:user)

      content = """
      A post with :firefox: and :blank:

      and newlines
      """

      # User input gets trimmed in ActivityDraft
      expected_content = String.trim(content)
      expected_raw_content = "A post with :firefox: and :blank:<br><br>and newlines"

      {:ok, activity} = CommonAPI.actor_status(user, %{content: content})

      status = ActorStatusView.render("show.json", activity: activity)
      status_content = status.content
      status_raw_content = status.raw_content
      status_emojis = status.emojis

      assert status_content == expected_content
      assert status_raw_content == expected_raw_content

      for emoji <- ["firefox", "blank"] do
        assert Enum.any?(status_emojis, fn %{shortcode: shortcode} ->
                 shortcode == emoji
               end)
      end
    end
  end
end
