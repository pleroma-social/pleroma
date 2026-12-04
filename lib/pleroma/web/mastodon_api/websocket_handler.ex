# Pleroma: A lightweight social networking server
# Copyright © 2017-2022 Pleroma Authors <https://pleroma.social/>
# SPDX-License-Identifier: AGPL-3.0-only

defmodule Pleroma.Web.MastodonAPI.WebsocketHandler do
  require Logger

  alias Pleroma.Repo
  alias Pleroma.User
  alias Pleroma.Web.OAuth.Token
  alias Pleroma.Web.OAuth.Token.StreamClose
  alias Pleroma.Web.Streamer
  alias Pleroma.Web.StreamerView

  @behaviour Phoenix.Socket.Transport

  # Client ping period.
  @tick :timer.seconds(30)

  @impl Phoenix.Socket.Transport
  def child_spec(_opts), do: :ignore

  # This only prepares the connection and is not in the process yet
  @impl Phoenix.Socket.Transport
  def connect(%{params: params} = transport_info) do
    with access_token <- find_access_token(transport_info),
         {:ok, user, oauth_token} <- authenticate_request(access_token),
         {:ok, topic} <-
           Streamer.get_topic(params["stream"], user, oauth_token, params) do
      topics =
        if topic do
          [topic]
        else
          []
        end

      state = %{
        user: user,
        topics: topics,
        oauth_token: oauth_token,
        count: 0,
        timer: nil
      }

      {:ok, state}
    else
      {:error, :bad_topic} ->
        Logger.debug("#{__MODULE__} bad topic #{inspect(logged_params(transport_info))}")

        {:error, :bad_topic}

      {:error, :unauthorized} ->
        Logger.debug(
          "#{__MODULE__} authentication error: #{inspect(logged_params(transport_info))}"
        )

        {:error, :unauthorized}
    end
  end

  # The connect params, filtered like every other logged param: they can carry the access token.
  # The headers are left out, since the token can also arrive in Sec-WebSocket-Protocol.
  defp logged_params(%{params: params}), do: Phoenix.Logger.filter_values(params)
  defp logged_params(_), do: %{}

  # All subscriptions/links and messages cannot be created
  # until the processed is launched with init/1
  @impl Phoenix.Socket.Transport
  def init(state) do
    # A token deletion closes this socket even with no stream. Before the topics, so no push gets
    # ahead of the close it sends itself if the token is already gone.
    StreamClose.register_socket(state.oauth_token)
    Enum.each(state.topics, fn topic -> Streamer.add_socket(topic, state.oauth_token) end)

    Process.send_after(self(), :ping, @tick)

    {:ok, state}
  end

  @impl Phoenix.Socket.Transport
  def handle_in({text, [opcode: :text]}, state) do
    case Jason.decode(text) do
      {:ok, %{} = event} ->
        handle_client_event(event, state)

      _ ->
        # The text can carry a token; log its size only.
        Logger.error("#{__MODULE__} received non-JSON event (#{byte_size(text)} bytes)")
        {:ok, state}
    end
  end

  def handle_in({payload, opts} = _frame, state) when is_binary(payload) do
    Logger.error("#{__MODULE__} received frame #{inspect(opts)} (#{byte_size(payload)} bytes)")

    {:ok, state}
  end

  def handle_in(frame, state) do
    Logger.error("#{__MODULE__} received frame: #{inspect(frame)}")
    {:ok, state}
  end

  @impl Phoenix.Socket.Transport
  def handle_info({:render_with_user, view, template, item, topic}, state) do
    case active_user(state) do
      {:ok, %User{} = user} ->
        if Streamer.filtered_by_user?(user, item) do
          {:ok, state}
        else
          message = view.render(template, item, user, topic)
          {:push, {:text, message}, %{state | user: user}}
        end

      _ ->
        handle_info(:close, state)
    end
  end

  def handle_info({:text, text}, state) do
    case active_user(state) do
      {:ok, _} -> {:push, {:text, text}, state}
      :inactive -> handle_info(:close, state)
    end
  end

  def handle_info(:ping, state) do
    Process.send_after(self(), :ping, @tick)

    {:push, {:ping, ""}, state}
  end

  def handle_info(:close, state) do
    {:stop, {:closed, ~c"connection closed by server"}, state}
  end

  def handle_info(msg, state) do
    Logger.debug("#{__MODULE__} received info: #{inspect(msg)}")

    {:ok, state}
  end

  @impl Phoenix.Socket.Transport
  def terminate(reason, state) do
    Logger.debug(
      "#{__MODULE__} terminating websocket connection for user #{(state.user || %{id: "anonymous"}).id}, topics #{state.topics || "?"}: #{inspect(reason)})"
    )

    Enum.each(state.topics, fn topic -> Streamer.remove_socket(topic) end)
    :ok
  end

  # Public streams without authentication.
  defp authenticate_request(nil) do
    {:ok, nil, nil}
  end

  # Authenticated streams.
  defp authenticate_request(access_token) do
    with oauth_token = %Token{user_id: user_id} <- Repo.get_by(Token, token: access_token),
         # As HTTP: OAuthPlug refuses an expired token, UserEnabledPlug an inactive account.
         false <- Token.expired?(oauth_token),
         user = %User{} <- User.get_cached_by_id(user_id),
         :active <- User.account_status(user) do
      {:ok, user, oauth_token}
    else
      _ -> {:error, :unauthorized}
    end
  end

  # HTTP checks the account on every request (UserEnabledPlug). An authenticated socket reads it
  # from the user cache before every push and closes once it is not active (deactivated, deleted,
  # forced password reset, pending approval or confirmation). Anonymous sockets have no account.
  defp active_user(%{user: nil}), do: {:ok, nil}

  defp active_user(%{user: %User{ap_id: ap_id}}) do
    with %User{} = user <- User.get_cached_by_ap_id(ap_id),
         :active <- User.account_status(user) do
      {:ok, user}
    else
      _ -> :inactive
    end
  end

  defp handle_client_event(%{"type" => "subscribe", "stream" => _topic} = params, state) do
    with {_, {:ok, topic}} <-
           {:topic, Streamer.get_topic(params["stream"], state.user, state.oauth_token, params)},
         {_, false} <- {:subscribed, topic in state.topics} do
      Streamer.add_socket(topic, state.oauth_token)

      message =
        StreamerView.render("pleroma_respond.json", %{type: "subscribe", result: "success"})

      {:reply, :ok, {:text, message}, %{state | topics: [topic | state.topics]}}
    else
      {:subscribed, true} ->
        message =
          StreamerView.render("pleroma_respond.json", %{type: "subscribe", result: "ignored"})

        {:reply, :error, {:text, message}, state}

      {:topic, {:error, error}} ->
        message =
          StreamerView.render("pleroma_respond.json", %{
            type: "subscribe",
            result: "error",
            error: error
          })

        {:reply, :error, {:text, message}, state}
    end
  end

  defp handle_client_event(%{"type" => "unsubscribe", "stream" => _topic} = params, state) do
    with {_, {:ok, topic}} <-
           {:topic, Streamer.get_topic(params["stream"], state.user, state.oauth_token, params)},
         {_, true} <- {:subscribed, topic in state.topics} do
      Streamer.remove_socket(topic)

      message =
        StreamerView.render("pleroma_respond.json", %{type: "unsubscribe", result: "success"})

      {:reply, :ok, {:text, message}, %{state | topics: List.delete(state.topics, topic)}}
    else
      {:subscribed, false} ->
        message =
          StreamerView.render("pleroma_respond.json", %{type: "unsubscribe", result: "ignored"})

        {:reply, :error, {:text, message}, state}

      {:topic, {:error, error}} ->
        message =
          StreamerView.render("pleroma_respond.json", %{
            type: "unsubscribe",
            result: "error",
            error: error
          })

        {:reply, :error, {:text, message}, state}
    end
  end

  defp handle_client_event(
         %{"type" => "pleroma:authenticate", "token" => access_token} = _params,
         state
       ) do
    with {:auth, nil, nil} <- {:auth, state.user, state.oauth_token},
         {:ok, user, oauth_token} <- authenticate_request(access_token) do
      # A token deletion closes this socket even with no stream.
      StreamClose.register_socket(oauth_token)

      message =
        StreamerView.render("pleroma_respond.json", %{
          type: "pleroma:authenticate",
          result: "success"
        })

      {:reply, :ok, {:text, message}, %{state | user: user, oauth_token: oauth_token}}
    else
      {:auth, _, _} ->
        message =
          StreamerView.render("pleroma_respond.json", %{
            type: "pleroma:authenticate",
            result: "error",
            error: :already_authenticated
          })

        {:reply, :error, {:text, message}, state}

      _ ->
        message =
          StreamerView.render("pleroma_respond.json", %{
            type: "pleroma:authenticate",
            result: "error",
            error: :unauthorized
          })

        {:reply, :error, {:text, message}, state}
    end
  end

  defp handle_client_event(params, state) do
    Logger.error(
      "#{__MODULE__} received unknown event: #{inspect(Phoenix.Logger.filter_values(params))}"
    )

    {:ok, state}
  end

  def handle_error(conn, :unauthorized) do
    Plug.Conn.send_resp(conn, 401, "Unauthorized")
  end

  def handle_error(conn, _reason) do
    Plug.Conn.send_resp(conn, 404, "Not Found")
  end

  defp find_access_token(%{connect_info: %{sec_websocket_headers: sec_headers}} = transport_info) do
    find_sec_websocket_protocol(sec_headers) || find_access_token_from_params(transport_info)
  end

  defp find_access_token(transport_info), do: find_access_token_from_params(transport_info)

  defp find_sec_websocket_protocol(sec_headers) do
    Enum.find_value(sec_headers, fn
      {"sec-websocket-protocol", protocols} -> protocols |> Plug.Conn.Utils.list() |> List.first()
      _ -> nil
    end)
  end

  defp find_access_token_from_params(%{params: %{"access_token" => token}}), do: token

  defp find_access_token_from_params(_), do: nil
end
