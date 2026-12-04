# Pleroma: A lightweight social networking server
# Copyright © 2017-2026 Pleroma Authors <https://pleroma.social/>
# SPDX-License-Identifier: AGPL-3.0-only

# A streaming socket keeps only the authority its token and account would get over HTTP: deleting
# the token closes every socket it authenticated, an expired token cannot open one, and an account
# that is not active can neither open a socket nor keep one streaming.
defmodule Pleroma.Integration.SocketAuthorityTest do
  # Needs a streamer, needs to stay synchronous
  use Pleroma.DataCase

  import Phoenix.ConnTest, only: [build_conn: 0, delete: 2, response: 2]
  import Plug.Conn, only: [put_req_header: 3]
  import Pleroma.Factory

  alias Pleroma.Integration.WebsocketClient
  alias Pleroma.User
  alias Pleroma.Web.CommonAPI
  alias Pleroma.Web.MastodonAPI.WebsocketHandler
  alias Pleroma.Web.OAuth.App
  alias Pleroma.Web.OAuth.Token
  alias Pleroma.Web.OAuth.Token.StreamClose
  alias Pleroma.Web.Streamer

  @moduletag needs_streamer: true, capture_log: true

  @endpoint Pleroma.Web.Endpoint

  @path Pleroma.Web.Endpoint.url()
        |> URI.parse()
        |> Map.put(:scheme, "ws")
        |> Map.put(:path, "/api/v1/streaming")
        |> URI.to_string()

  defp start_socket(qs), do: WebsocketClient.start_link(self(), @path <> qs, [])

  # Opens a socket and monitors its client, so a test can tell which socket the server closed.
  defp open(token, stream \\ "user") do
    stream_param = if stream, do: "stream=#{stream}&", else: ""
    {:ok, pid} = start_socket("?#{stream_param}access_token=#{token.token}")
    {pid, Process.monitor(pid)}
  end

  defp assert_closed({_pid, ref}), do: assert_receive({:DOWN, ^ref, :process, _, _}, 1_000)

  defp refute_closed({pid, ref}) do
    refute_receive {:DOWN, ^ref, :process, _, _}, 200
    assert Process.alive?(pid)
  end

  defp token_exists?(%Token{id: id}), do: Repo.get(Token, id) != nil

  defp authenticate_in_band(pid, token) do
    WebsocketClient.send_text(
      pid,
      Jason.encode!(%{type: "pleroma:authenticate", token: token.token})
    )

    assert_receive {:text, raw}, 1_000
    Jason.decode!(raw)["payload"] |> Jason.decode!()
  end

  describe "deleting a token closes every socket it authenticated" do
    setup do
      user = insert(:user)

      %{
        user: user,
        token: insert(:oauth_token, user: user),
        kept: insert(:oauth_token, user: user, scopes: ["read", "write"])
      }
    end

    test "closes the sockets of every token in a batch with one registry pass", ctx do
      third = insert(:oauth_token, user: ctx.user)
      unrelated = insert(:oauth_token, user: insert(:user))
      parent = self()

      sockets =
        for token <- [ctx.token, ctx.kept, third, unrelated] do
          Task.async(fn ->
            Streamer.add_socket("user", token)
            Streamer.add_socket("user:notification", token)
            send(parent, {:registered, self()})

            receive do
              :check_close -> Process.info(self(), :messages)
            end
          end)
        end

      for %{pid: pid} <- sockets do
        assert_receive {:registered, ^pid}
      end

      StreamClose.close_now([ctx.token.id, third.id])

      for %{pid: pid} <- sockets, do: send(pid, :check_close)

      assert Enum.map(sockets, &Task.await/1) ==
               [{:messages, [:close]}, {:messages, []}, {:messages, [:close]}, {:messages, []}]
    end

    test "DELETE /api/oauth_tokens/:id closes that token's socket, not the caller's", ctx do
      revoked = open(ctx.token)
      caller = open(ctx.kept)

      build_conn()
      |> put_req_header("authorization", "Bearer #{ctx.kept.token}")
      |> delete("/api/oauth_tokens/#{ctx.token.id}")
      |> response(201)

      refute token_exists?(ctx.token)
      assert_closed(revoked)
      refute_closed(caller)
    end

    test "signing out of all apps closes every socket of the user, not another user's", ctx do
      stranger = insert(:oauth_token, user: insert(:user))
      sockets = [open(ctx.token), open(ctx.token, "user:notification"), open(ctx.kept)]
      untouched = open(stranger)

      User.global_sign_out(ctx.user)

      Enum.each(sockets, &assert_closed/1)
      refute_closed(untouched)
    end

    test "a password reset closes every socket of the user", ctx do
      sockets = [open(ctx.token), open(ctx.kept, "direct")]

      assert {:ok, _} =
               User.reset_password(ctx.user, %{
                 password: "n3w-pass",
                 password_confirmation: "n3w-pass"
               })

      Enum.each(sockets, &assert_closed/1)
    end

    test "a password reset that fails keeps the tokens and their sockets", ctx do
      socket = open(ctx.token)

      assert {:error, _} =
               User.reset_password(ctx.user, %{
                 password: "n3w-pass",
                 password_confirmation: "something else"
               })

      assert token_exists?(ctx.token)
      refute_closed(socket)
    end

    test "the expired-token purge closes the token's socket", ctx do
      socket = open(ctx.token)

      Pleroma.Workers.PurgeExpiredToken.perform(%Oban.Job{
        args: %{"token_id" => ctx.token.id, "mod" => to_string(Token)}
      })

      refute token_exists?(ctx.token)
      assert_closed(socket)
    end

    # `PurgeExpiredToken` also deletes `Pleroma.MFA.Token` rows, whose ids overlap OAuth ids.
    test "purging an MFA token closes no OAuth socket with the same id", ctx do
      socket = open(ctx.token)

      StreamClose.deleted({:ok, %Pleroma.MFA.Token{id: ctx.token.id}})

      refute_closed(socket)
    end

    test "deleting an app closes the sockets of every token it issued, not another app's", ctx do
      other_user_token = insert(:oauth_token, user: insert(:user), app: ctx.token.app)
      elsewhere = open(ctx.kept)
      sockets = [open(ctx.token), open(other_user_token)]

      assert {:ok, _} = App.destroy(ctx.token.app.id)

      Enum.each(sockets, &assert_closed/1)
      refute_closed(elsewhere)
    end

    test "deleting an app selects only its tokens' sockets in one registry pass", ctx do
      other_token = insert(:oauth_token, user: ctx.user, app: ctx.token.app)

      [first, second, elsewhere] =
        for token <- [ctx.token, other_token, ctx.kept] do
          {:ok, pid} = start_socket("")
          assert %{"result" => "success"} = authenticate_in_band(pid, token)
          {pid, Process.monitor(pid)}
        end

      registry = Streamer.registry()
      session = :trace.session_create(:app_socket_close, self(), [])
      on_exit(fn -> :trace.session_destroy(session) end)

      :trace.function(
        session,
        {Registry, :select, 2},
        [{[registry, :_], [], [{:return_trace}]}],
        []
      )

      :trace.function(session, {StreamClose, :close_now, 1}, [{:_, [], [{:return_trace}]}], [])

      :trace.process(session, Process.whereis(Pleroma.TaskSupervisor), true, [
        :call,
        :set_on_spawn
      ])

      assert {:ok, _} = App.destroy(ctx.token.app.id)

      assert_receive {:trace, task, :call, {Registry, :select, [^registry, _]}}, 1_000
      assert_receive {:trace, ^task, :return_from, {Registry, :select, 2}, entries}, 1_000
      assert [first_pid, second_pid] = entries
      assert is_pid(first_pid) and is_pid(second_pid) and first_pid != second_pid
      assert_receive {:trace, ^task, :return_from, {StreamClose, :close_now, 1}, :ok}, 1_000
      refute_received {:trace, ^task, :call, {Registry, :select, [^registry, _]}}

      assert_closed(first)
      assert_closed(second)
      refute_closed(elsewhere)
    end

    test "the orphan-app cleanup closes the sockets of the tokens it deletes", ctx do
      app = insert(:oauth_app, inserted_at: NaiveDateTime.add(NaiveDateTime.utc_now(), -3_600))
      token = insert(:oauth_token, user: ctx.user, app: app)
      socket = open(token)
      elsewhere = open(ctx.kept)

      App.remove_orphans()

      refute token_exists?(token)
      assert_closed(socket)
      refute_closed(elsewhere)
    end

    test "a socket opened with no stream closes when its token is revoked", ctx do
      socket = open(ctx.token, nil)

      Token.Strategy.Revoke.revoke(ctx.token)

      assert_closed(socket)
    end

    test "a socket authenticated in-band before any stream closes when its token is deleted",
         ctx do
      {:ok, pid} = start_socket("")
      socket = {pid, Process.monitor(pid)}
      assert %{"result" => "success"} = authenticate_in_band(pid, ctx.token)

      Token.delete_user_token(ctx.user, ctx.token.id)

      assert_closed(socket)
    end

    # The connect reads the token before `init/1` registers the socket; a deletion whose close
    # runs in between would miss it. `init/1` runs in the socket process, here the test process.
    # The re-read must come after the token registration, or a close between the two still misses
    # it, and before the stream topics, or a push could get ahead of the self-close: a telemetry
    # handler records what the socket has registered when the token is read.
    test "a token deleted between the connect's read and init/1 closes the socket", ctx do
      Repo.delete!(ctx.token)
      test_pid = self()
      handler = "socket-authority-#{inspect(test_pid)}"

      :telemetry.attach(
        handler,
        [:pleroma, :repo, :query],
        fn
          _, _, %{source: "oauth_tokens"}, _ ->
            keys = Registry.keys(Streamer.registry(), test_pid)
            send(test_pid, {:registered_at_read, keys})

          _, _, _, _ ->
            :ok
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)

      {:ok, _} = WebsocketHandler.init(%{topics: ["public"], oauth_token: ctx.token})

      assert_received :close
      assert_received {:registered_at_read, [token_key]}
      refute token_key == "public"
      refute_received {:registered_at_read, _}
    end

    test "init/1 with a live token does not close the socket", ctx do
      {:ok, _} = WebsocketHandler.init(%{topics: [], oauth_token: ctx.token})

      refute_received :close
    end
  end

  describe "a socket keeps only the authority HTTP would grant" do
    setup do
      user = insert(:user)
      %{user: user, token: insert(:oauth_token, user: user)}
    end

    test "a deactivated account cannot open an authenticated socket", ctx do
      {:ok, _} = User.set_activation(ctx.user, false)

      assert {:error, %WebSockex.RequestError{code: 401}} =
               start_socket("?stream=user&access_token=#{ctx.token.token}")
    end

    test "an account with a forced password reset cannot open an authenticated socket", ctx do
      {:ok, _} = User.force_password_reset(ctx.user)

      assert {:error, %WebSockex.RequestError{code: 401}} =
               start_socket("?stream=user&access_token=#{ctx.token.token}")
    end

    test "an expired token cannot open an authenticated socket", ctx do
      expired =
        insert(:oauth_token,
          user: ctx.user,
          valid_until: NaiveDateTime.add(NaiveDateTime.utc_now(), -60)
        )

      assert {:error, %WebSockex.RequestError{code: 401}} =
               start_socket("?stream=user&access_token=#{expired.token}")
    end

    test "a deactivated account cannot authenticate in-band", ctx do
      {:ok, _} = User.set_activation(ctx.user, false)
      {:ok, pid} = start_socket("")

      assert %{"result" => "error", "error" => "unauthorized"} =
               authenticate_in_band(pid, ctx.token)
    end

    test "an expired token cannot authenticate in-band", ctx do
      expired =
        insert(:oauth_token,
          user: ctx.user,
          valid_until: NaiveDateTime.add(NaiveDateTime.utc_now(), -60)
        )

      {:ok, pid} = start_socket("")

      assert %{"result" => "error", "error" => "unauthorized"} =
               authenticate_in_band(pid, expired)
    end

    test "a forced password reset closes the open socket at the next push, unsent", ctx do
      author = insert(:user)
      {:ok, _, _, _} = CommonAPI.follow(author, ctx.user)
      socket = open(ctx.token)

      {:ok, _} = User.force_password_reset(ctx.user)
      {:ok, _} = CommonAPI.post(author, %{status: "followers only", visibility: "private"})

      assert_closed(socket)
      refute_received {:text, _}
    end

    # The DM's per-user render on `direct` closes the socket before its pre-rendered
    # conversation push is handled.
    test "a forced password reset keeps a new DM off the open direct socket and closes it",
         ctx do
      author = insert(:user)
      socket = open(ctx.token, "direct")

      {:ok, _} = User.force_password_reset(ctx.user)

      # The conversation push renders inside the post's transaction, and a cold block or mute
      # cache is filled from Cachex's own process, which waits on the sandbox connection the
      # transaction holds. Warm them first.
      for user <- [author, ctx.user] do
        User.cached_blocked_users_ap_ids(user)
        User.cached_muted_users_ap_ids(user)
      end

      {:ok, _} =
        CommonAPI.post(author, %{status: "@#{ctx.user.nickname} hi", visibility: "direct"})

      assert_closed(socket)
      refute_received {:text, _}
    end

    # Deactivation unfollows everyone and inactive recipients are dropped from user and direct
    # pushes, so these use the public stream: rendered per user, and a pre-rendered delete event.
    test "deactivation closes the open socket at the next push, unsent", ctx do
      socket = open(ctx.token, "public")

      {:ok, _} = User.set_activation(ctx.user, false)
      {:ok, _} = CommonAPI.post(insert(:user), %{status: "public"})

      assert_closed(socket)
      refute_received {:text, _}
    end

    test "account deletion closes the open socket at the next pre-rendered push, unsent", ctx do
      author = insert(:user)
      {:ok, post} = CommonAPI.post(author, %{status: "public"})
      socket = open(ctx.token, "public")

      User.delete(ctx.user)
      {:ok, _} = CommonAPI.delete(post.id, author)

      assert_closed(socket)
      refute_received {:text, _}
    end

    test "an active account's socket takes a pre-rendered push and stays open", ctx do
      author = insert(:user)
      {:ok, post} = CommonAPI.post(author, %{status: "public"})
      socket = open(ctx.token, "public")

      {:ok, _} = CommonAPI.delete(post.id, author)

      assert_receive {:text, raw}, 1_000
      assert Jason.decode!(raw)["event"] == "delete"
      refute_closed(socket)
    end

    test "an anonymous socket takes a pre-rendered push and stays open" do
      author = insert(:user)
      {:ok, post} = CommonAPI.post(author, %{status: "public"})
      {:ok, pid} = start_socket("?stream=public")
      socket = {pid, Process.monitor(pid)}

      {:ok, _} = CommonAPI.delete(post.id, author)

      assert_receive {:text, raw}, 1_000
      assert Jason.decode!(raw)["event"] == "delete"
      refute_closed(socket)
    end
  end
end
