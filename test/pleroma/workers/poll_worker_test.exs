# Pleroma: A lightweight social networking server
# Copyright © 2017-2022 Pleroma Authors <https://pleroma.social/>
# SPDX-License-Identifier: AGPL-3.0-only

defmodule Pleroma.Workers.PollWorkerTest do
  use Pleroma.DataCase
  use Oban.Testing, repo: Pleroma.Repo

  import Pleroma.Factory

  alias Pleroma.Notification
  alias Pleroma.Web.Streamer
  alias Pleroma.Workers.PollWorker
  alias Pleroma.Workers.WebPusherWorker

  @tag needs_streamer: true
  test "local poll ending notification job" do
    user = insert(:user)
    question = insert(:question, user: user)
    activity = insert(:question_activity, question: question, user: user)

    PollWorker.schedule_poll_end(activity)

    expected_job_args = %{"activity_id" => activity.id, "op" => "poll_end"}

    assert_enqueued(args: expected_job_args)

    Streamer.add_socket("user:#{user.id}", nil)
    Streamer.add_socket("user:notification:#{user.id}", nil)

    [job] = all_enqueued(worker: PollWorker)
    PollWorker.perform(job)

    # Ensure notifications were streamed out when job executes
    [%{id: notification_id}] = Notification.for_user(user)

    for topic <- ["user:#{user.id}", "user:notification:#{user.id}"] do
      assert_received {:render_with_user, _, "notification.json", %{id: ^notification_id}, ^topic}
    end

    assert_enqueued(
      worker: WebPusherWorker,
      args: %{"op" => "web_push", "notification_id" => notification_id}
    )

    # Skip refreshing polls for local activities
    assert activity.local

    refute_enqueued(
      worker: PollWorker,
      args: %{"op" => "refresh", "activity_id" => activity.id}
    )
  end

  test "remote poll ending notification job schedules refresh" do
    user = insert(:user, local: false)
    question = insert(:question, user: user)
    activity = insert(:question_activity, question: question, user: user)

    PollWorker.schedule_poll_end(activity)

    expected_job_args = %{"activity_id" => activity.id, "op" => "poll_end"}

    assert_enqueued(args: expected_job_args)

    [job] = all_enqueued(worker: PollWorker)
    PollWorker.perform(job)

    refute activity.local

    assert_enqueued(
      worker: PollWorker,
      args: %{"op" => "refresh", "activity_id" => activity.id}
    )
  end

  @tag needs_streamer: true
  test "poll refresh" do
    user = insert(:user, local: false)
    question = insert(:question, user: user)
    activity = insert(:question_activity, question: question)

    PollWorker.new(%{"op" => "refresh", "activity_id" => activity.id})
    |> Oban.insert()

    expected_job_args = %{"activity_id" => activity.id, "op" => "refresh"}

    assert_enqueued(args: expected_job_args)

    Streamer.add_socket("public", nil)
    Streamer.add_socket("public:local", nil)

    [job] = all_enqueued(worker: PollWorker)
    PollWorker.perform(job)

    # Ensure updates are streamed out
    for stream <- ["public", "public:local"] do
      assert_received {:text, event}

      assert %{"event" => "update", "stream" => [^stream], "payload" => payload} =
               Jason.decode!(event)

      assert Jason.decode!(payload)["id"] == activity.id
    end
  end
end
