# Pleroma: A lightweight social networking server
# Copyright © 2017-2026 Pleroma Authors <https://pleroma.social/>
# SPDX-License-Identifier: AGPL-3.0-only

defmodule Pleroma.Web.OAuth.Token.StreamClose do
  @moduledoc """
  Closes the streaming sockets of deleted OAuth tokens.

  Each path in this VM that deletes `oauth_tokens` rows goes through `delete_all/1`, `deleted/1`,
  `delete_all_returning_ids/1` or `Repo.delete/1` with `close/1` after its transaction, or
  `delete_app/1`, which close the sockets of exactly the deleted tokens once the deletion has
  committed. The one exception is the database cascade when a user row is deleted, whose account
  is already inactive, so its sockets close on their next push. A deletion in another VM (a
  `mix` task on a source install, `pleroma_ctl` with `PLEROMA_CTL_RPC_DISABLED`, direct SQL)
  closes nothing: the sockets live in the server's VM.

  `Pleroma.Web.Streamer.close_streams_by_oauth_token_ids/1` finds sockets by their registered
  token ids, so an authenticated socket registers itself under its token (`register_socket/1`),
  whether or not it has a stream yet.
  """

  import Ecto.Query, only: [from: 2, select: 3]

  alias Pleroma.Repo
  alias Pleroma.Web.OAuth.App
  alias Pleroma.Web.OAuth.Token
  alias Pleroma.Web.Streamer

  # An atom: no streamed topic (always a string) can dispatch to it.
  @socket_key :oauth_token_socket

  @doc """
  Deletes the tokens `query` selects and closes their sockets. Returns `Repo.delete_all/1`'s
  `{count, nil}`.

  Call it outside a transaction: inside one, the close would run before the commit, and a client
  reconnecting in between would authenticate with the not yet deleted token. Use
  `delete_all_returning_ids/1` there and pass the ids to `close/1` after the commit.
  """
  @spec delete_all(Ecto.Queryable.t()) :: {non_neg_integer(), nil}
  def delete_all(query) do
    {count, ids} = delete_all_returning_ids(query)
    close(ids)
    {count, nil}
  end

  @doc "Deletes the tokens `query` selects, returning `{count, ids}` of exactly the deleted rows."
  @spec delete_all_returning_ids(Ecto.Queryable.t()) :: {non_neg_integer(), [pos_integer()]}
  def delete_all_returning_ids(query) do
    query |> select([t], t.id) |> Repo.delete_all()
  end

  @doc "Passes a `Repo.delete/1` result through, closing the token's sockets if it deleted one."
  @spec deleted(result) :: result when result: any()
  def deleted({:ok, %Token{id: id}} = result) do
    close([id])
    result
  end

  def deleted(result), do: result

  @doc """
  Deletes an app as `Repo.delete/1` does, deleting its tokens first so their sockets close.
  The app's `has_many` `on_delete: :delete_all` would delete them without closing anything.
  """
  @spec delete_app(App.t()) :: {:ok, App.t()} | {:error, Ecto.Changeset.t()}
  def delete_app(%App{id: app_id} = app) do
    Repo.transaction(fn ->
      {_, ids} = delete_all_returning_ids(from(t in Token, where: t.app_id == ^app_id))

      case Repo.delete(app) do
        {:ok, app} -> {app, ids}
        {:error, changeset} -> Repo.rollback(changeset)
      end
    end)
    |> case do
      {:ok, {app, ids}} ->
        close(ids)
        {:ok, app}

      error ->
        error
    end
  end

  @doc """
  Registers the calling socket process under its token, then sends it `:close` if the token is
  already gone. Anonymous sockets have none.

  The socket read its token before registering, so a deletion whose close ran in between found
  nothing to close. Reading again after registering closes that gap: either this read sees the
  deletion, or the deletion commits later and its close finds the registration.
  """
  @spec register_socket(Token.t() | nil) :: :ok
  def register_socket(nil), do: :ok

  def register_socket(%Token{id: id} = token) do
    Streamer.add_socket(@socket_key, token)
    if not Repo.exists?(from(t in Token, where: t.id == ^id)), do: send(self(), :close)
    :ok
  end

  @doc "Closes the sockets of the tokens with these ids, in a supervised task."
  @spec close([pos_integer()]) :: :ok
  def close([]), do: :ok

  def close(ids) do
    # No streamer registry, no socket to close here: a mix task's VM, or a test without one.
    if Process.whereis(Streamer.registry()) do
      # MFA form, so a crash report names the token ids.
      Task.Supervisor.start_child(Pleroma.TaskSupervisor, __MODULE__, :close_now, [ids])
    end

    :ok
  end

  @doc false
  def close_now(ids) do
    Streamer.close_streams_by_oauth_token_ids(ids)
    :ok
  end
end
