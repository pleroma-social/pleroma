# Pleroma: A lightweight social networking server
# Copyright © 2017-2022 Pleroma Authors <https://pleroma.social/>
# SPDX-License-Identifier: AGPL-3.0-only

defmodule Pleroma.Web.ActivityPub.MRF.MediaProxyWarmingPolicyTest do
  use ExUnit.Case
  use Pleroma.Tests.Helpers

  alias Pleroma.UnstubbedConfigMock, as: ConfigMock
  alias Pleroma.Web.ActivityPub.MRF
  alias Pleroma.Web.ActivityPub.MRF.MediaProxyWarmingPolicy
  alias Pleroma.Web.MediaProxy

  import Mox

  @message %{
    "type" => "Create",
    "object" => %{
      "type" => "Note",
      "content" => "content",
      "attachment" => [
        %{"url" => [%{"href" => "http://example.com/image.jpg"}]}
      ]
    }
  }

  @message_with_history %{
    "type" => "Create",
    "object" => %{
      "type" => "Note",
      "content" => "content",
      "formerRepresentations" => %{
        "orderedItems" => [
          %{
            "type" => "Note",
            "content" => "content",
            "attachment" => [
              %{"url" => [%{"href" => "http://example.com/image.jpg"}]}
            ]
          }
        ]
      }
    }
  }

  setup do
    ConfigMock
    |> stub_with(Pleroma.Test.StaticConfig)

    Tesla.Mock.mock(fn %{method: :get} = env ->
      send(self(), {:prefetch, env})
      {:ok, %Tesla.Env{status: 200}}
    end)

    :ok
  end

  setup do: clear_config([:media_proxy, :enabled], true)

  test "it prefetches media proxy URIs" do
    MediaProxyWarmingPolicy.filter(@message)

    assert_received {:prefetch, %{url: url, opts: opts}}
    assert url == MediaProxy.preview_url("http://example.com/image.jpg")
    refute Keyword.has_key?(opts, :follow_redirect)
    refute Keyword.has_key?(opts, :force_redirect)
  end

  test "it does nothing when no attachments are present" do
    object =
      @message["object"]
      |> Map.delete("attachment")

    message =
      @message
      |> Map.put("object", object)

    MediaProxyWarmingPolicy.filter(message)
    refute_received {:prefetch, _}
  end

  test "history-aware" do
    MRF.filter_one(MediaProxyWarmingPolicy, @message_with_history)

    assert_received {:prefetch, _}
  end

  test "works with Updates" do
    MRF.filter_one(MediaProxyWarmingPolicy, @message_with_history |> Map.put("type", "Update"))

    assert_received {:prefetch, _}
  end
end
