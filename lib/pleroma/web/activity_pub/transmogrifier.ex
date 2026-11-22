# Pleroma: A lightweight social networking server
# Copyright © 2017-2022 Pleroma Authors <https://pleroma.social/>
# SPDX-License-Identifier: AGPL-3.0-only

defmodule Pleroma.Web.ActivityPub.Transmogrifier do
  @moduledoc """
  A module to handle coding from internal to wire ActivityPub and back.
  """
  @behaviour Pleroma.Web.ActivityPub.Transmogrifier.API
  alias Pleroma.Activity
  alias Pleroma.EctoType.ActivityPub.ObjectValidators
  alias Pleroma.Emoji
  alias Pleroma.Maps
  alias Pleroma.Object
  alias Pleroma.Object.Containment
  alias Pleroma.Repo
  alias Pleroma.User
  alias Pleroma.Web.ActivityPub.ActivityPub
  alias Pleroma.Web.ActivityPub.Builder
  alias Pleroma.Web.ActivityPub.ObjectValidator
  alias Pleroma.Web.ActivityPub.ObjectValidators.CommonFixes
  alias Pleroma.Web.ActivityPub.ObjectValidators.TagValidator
  alias Pleroma.Web.ActivityPub.Pipeline
  alias Pleroma.Web.ActivityPub.Utils
  alias Pleroma.Web.ActivityPub.Visibility
  alias Pleroma.Web.Federator

  import Pleroma.Web.Utils.Guards, only: [not_empty_string: 1]

  require Pleroma.Constants

  @supported_types Pleroma.Constants.activity_types() ++
                     Pleroma.Constants.object_types() ++ Pleroma.Constants.actor_types()

  @doc """
  Modifies an incoming AP object (mastodon format) to our internal format.
  """
  def fix_object(object, options \\ []) do
    object
    |> strip_internal_fields()
    |> fix_actor()
    |> fix_url()
    |> fix_attachments()
    |> fix_context()
    |> fix_in_reply_to(options)
    |> fix_emoji()
    |> fix_tag()
    |> fix_content_map()
    |> fix_addressing()
    |> fix_summary()
    |> fix_history(&fix_object/1)
  end

  defp maybe_fix_object(%{"attributedTo" => _} = object), do: fix_object(object)
  defp maybe_fix_object(object), do: object

  defp fix_history(%{"formerRepresentations" => %{"orderedItems" => list}} = obj, fix_fun)
       when is_list(list) do
    update_in(obj["formerRepresentations"]["orderedItems"], fn h -> Enum.map(h, fix_fun) end)
  end

  defp fix_history(obj, _), do: obj

  defp fix_recursive(obj, fun) do
    # unlike Erlang, Elixir does not support recursive inline functions
    # which would allow us to avoid reconstructing this on every recursion
    rec_fun = fn
      obj when is_map(obj) -> fix_recursive(obj, fun)
      # there may be simple AP IDs in history (or object field)
      obj -> obj
    end

    obj
    |> fun.()
    |> fix_history(rec_fun)
    |> then(fn
      %{"object" => object} = doc when is_map(object) ->
        update_in(doc["object"], rec_fun)

      apdoc ->
        apdoc
    end)
  end

  def fix_summary(%{"summary" => nil} = object) do
    Map.put(object, "summary", "")
  end

  def fix_summary(%{"summary" => _} = object) do
    # summary is present, nothing to do
    object
  end

  def fix_summary(object), do: Map.put(object, "summary", "")

  def fix_addressing_list(map, field) do
    addrs = map[field]

    cond do
      is_list(addrs) ->
        Map.put(map, field, Enum.filter(addrs, &is_binary/1))

      is_binary(addrs) ->
        Map.put(map, field, [addrs])

      true ->
        Map.put(map, field, [])
    end
  end

  @doc """
  Bovine compatibility
  https://codeberg.org/bovine/bovine/issues/53
  """
  def fix_addressing_public(map, field) do
    addrs = Map.get(map, field, []) |> List.wrap()

    Map.put(
      map,
      field,
      Enum.map(addrs, fn
        "Public" -> Pleroma.Constants.as_public()
        "as:Public" -> Pleroma.Constants.as_public()
        x -> x
      end)
    )
  end

  # if directMessage flag is set to true, leave the addressing alone
  def fix_explicit_addressing(%{"directMessage" => true} = object, _follower_collection),
    do: object

  def fix_explicit_addressing(%{"to" => to, "cc" => cc} = object, follower_collection) do
    explicit_mentions =
      Utils.determine_explicit_mentions(object) ++
        [Pleroma.Constants.as_public(), follower_collection]

    explicit_to = Enum.filter(to, fn x -> x in explicit_mentions end)
    explicit_cc = Enum.filter(to, fn x -> x not in explicit_mentions end)

    final_cc =
      (cc ++ explicit_cc)
      |> Enum.filter(& &1)
      |> Enum.reject(fn x -> String.ends_with?(x, "/followers") and x != follower_collection end)
      |> Enum.uniq()

    object
    |> Map.put("to", explicit_to)
    |> Map.put("cc", final_cc)
  end

  # if as:Public is addressed, then make sure the followers collection is also addressed
  # so that the activities will be delivered to local users.
  def fix_implicit_addressing(%{"to" => to, "cc" => cc} = object, followers_collection) do
    recipients = to ++ cc

    if followers_collection not in recipients do
      cond do
        Pleroma.Constants.as_public() in cc ->
          to = to ++ [followers_collection]
          Map.put(object, "to", to)

        Pleroma.Constants.as_public() in to ->
          cc = cc ++ [followers_collection]
          Map.put(object, "cc", cc)

        true ->
          object
      end
    else
      object
    end
  end

  def fix_addressing(object) do
    {:ok, %User{follower_address: follower_collection}} =
      object
      |> Containment.get_actor()
      |> User.get_or_fetch_by_ap_id()

    object
    |> fix_addressing_list("to")
    |> fix_addressing_list("cc")
    |> fix_addressing_list("bto")
    |> fix_addressing_list("bcc")
    |> fix_addressing_public("to")
    |> fix_addressing_public("cc")
    |> fix_addressing_public("bto")
    |> fix_addressing_public("bcc")
    |> fix_explicit_addressing(follower_collection)
    |> fix_implicit_addressing(follower_collection)
  end

  def fix_actor(%{"attributedTo" => actor} = object) do
    actor = Containment.get_actor(%{"actor" => actor})

    # TODO: Remove actor field for Objects
    object
    |> Map.put("actor", actor)
    |> Map.put("attributedTo", actor)
  end

  def fix_in_reply_to(object, options \\ [])

  def fix_in_reply_to(%{"inReplyTo" => in_reply_to} = object, options)
      when not is_nil(in_reply_to) do
    in_reply_to_id = prepare_in_reply_to(in_reply_to)

    object =
      cond do
        is_list(in_reply_to) ->
          if not_empty_string(in_reply_to_id) do
            Map.put(object, "inReplyTo", in_reply_to_id)
          else
            Map.delete(object, "inReplyTo")
          end

        is_map(in_reply_to) and is_nil(in_reply_to["id"]) and is_binary(in_reply_to["href"]) ->
          Map.put(object, "inReplyTo", in_reply_to["href"])

        is_map(in_reply_to) and is_nil(in_reply_to["id"]) and is_nil(in_reply_to["href"]) ->
          Map.delete(object, "inReplyTo")

        true ->
          object
      end

    depth = (options[:depth] || 0) + 1

    if not_empty_string(in_reply_to_id) and Federator.allowed_thread_distance?(depth) do
      with {:ok, replied_object} <- get_obj_helper(in_reply_to_id, options),
           %Activity{} <- Activity.get_create_by_object_ap_id(replied_object.data["id"]) do
        object
        |> Map.put("inReplyTo", replied_object.data["id"])
        |> Map.put("context", replied_object.data["context"] || object["conversation"])
        |> Map.drop(["conversation", "inReplyToAtomUri"])
      else
        _ ->
          object
      end
    else
      object
    end
  end

  def fix_in_reply_to(object, _options), do: object

  def fix_quote_url_and_maybe_fetch(object, options \\ []) do
    quote_url =
      case CommonFixes.fix_quote_url(object) do
        %{"quoteUrl" => quote_url} -> quote_url
        _ -> nil
      end

    with {:quoting?, true} <- {:quoting?, not is_nil(quote_url)},
         {:ok, quoted_object} <- get_obj_helper(quote_url, options),
         %Activity{} <- Activity.get_create_by_object_ap_id(quoted_object.data["id"]) do
      Map.put(object, "quoteUrl", quoted_object.data["id"])
    else
      {:quoting?, _} ->
        object

      _ ->
        object
    end
  end

  defp prepare_in_reply_to(in_reply_to) do
    cond do
      is_bitstring(in_reply_to) ->
        in_reply_to

      is_map(in_reply_to) && is_bitstring(in_reply_to["id"]) ->
        in_reply_to["id"]

      is_map(in_reply_to) && is_bitstring(in_reply_to["href"]) ->
        in_reply_to["href"]

      is_list(in_reply_to) && is_bitstring(Enum.at(in_reply_to, 0)) ->
        Enum.at(in_reply_to, 0)

      is_list(in_reply_to) && is_map(Enum.at(in_reply_to, 0)) ->
        in_reply_to
        |> Enum.at(0)
        |> prepare_in_reply_to()

      true ->
        ""
    end
  end

  def fix_context(object) do
    context = object["context"] || object["conversation"] || Utils.generate_context_id()

    object
    |> Map.put("context", context)
    |> Map.drop(["conversation"])
  end

  defp valid_http_url?(href) when is_binary(href) do
    match?({:ok, _}, ObjectValidators.Uri.cast(href))
  end

  defp valid_http_url?(_), do: false

  def fix_attachments(%{"attachment" => attachment} = object) when is_list(attachment) do
    attachments =
      Enum.map(attachment, fn
        data when is_map(data) ->
          url =
            cond do
              is_list(data["url"]) -> List.first(data["url"])
              is_map(data["url"]) -> data["url"]
              true -> nil
            end

          url_data = if is_map(url), do: url, else: %{}

          media_type =
            cond do
              is_bitstring(url_data["mediaType"]) &&
                  url_data["mediaType"] =~ Pleroma.Constants.mime_regex() ->
                url_data["mediaType"]

              is_bitstring(data["mediaType"]) &&
                  data["mediaType"] =~ Pleroma.Constants.mime_regex() ->
                data["mediaType"]

              is_bitstring(data["mimeType"]) && data["mimeType"] =~ Pleroma.Constants.mime_regex() ->
                data["mimeType"]

              true ->
                nil
            end

          href =
            cond do
              is_binary(url) -> url
              is_binary(url_data["href"]) -> url_data["href"]
              is_binary(data["url"]) -> data["url"]
              is_binary(data["href"]) -> data["href"]
              true -> nil
            end

          if href && valid_http_url?(href) do
            attachment_url =
              %{
                "href" => href,
                "type" => Map.get(url_data, "type", "Link")
              }
              |> Maps.put_if_present("mediaType", media_type)
              |> Maps.put_if_present("width", url_data["width"] || data["width"])
              |> Maps.put_if_present("height", url_data["height"] || data["height"])

            %{
              "url" => [attachment_url],
              "type" => data["type"] || "Document"
            }
            |> Maps.put_if_present("mediaType", media_type)
            |> Maps.put_if_present("name", data["name"])
            |> Maps.put_if_present("blurhash", data["blurhash"])
          else
            nil
          end

        _ ->
          nil
      end)
      |> Enum.filter(& &1)

    Map.put(object, "attachment", attachments)
  end

  def fix_attachments(%{"attachment" => attachment} = object) when is_map(attachment) do
    object
    |> Map.put("attachment", [attachment])
    |> fix_attachments()
  end

  def fix_attachments(object), do: object

  def fix_url(%{"url" => url} = object) when is_map(url) do
    Map.put(object, "url", url["href"])
  end

  def fix_url(%{"url" => url} = object) when is_list(url) do
    first_element = Enum.at(url, 0)

    url_string =
      cond do
        is_bitstring(first_element) -> first_element
        is_map(first_element) -> first_element["href"] || ""
        true -> ""
      end

    Map.put(object, "url", url_string)
  end

  def fix_url(object), do: object

  defp emoji_icon_url(icon) when is_binary(icon), do: icon

  defp emoji_icon_url(%{"url" => url}) when is_binary(url), do: url

  defp emoji_icon_url(%{"url" => %{"href" => href}}) when is_binary(href), do: href

  defp emoji_icon_url(%{"url" => [first | _]}) do
    cond do
      is_binary(first) -> first
      is_map(first) -> first["href"] || first["url"] || first["id"]
      true -> nil
    end
  end

  defp emoji_icon_url(%{"href" => href}) when is_binary(href), do: href

  defp emoji_icon_url(_), do: nil

  defp valid_emoji_icon_url(icon) do
    case emoji_icon_url(icon) do
      url when is_binary(url) -> if valid_http_url?(url), do: url
      _ -> nil
    end
  end

  def fix_emoji(%{"tag" => tags} = object) when is_list(tags) do
    emoji =
      tags
      |> Enum.filter(fn data ->
        is_map(data) and data["type"] == "Emoji" and is_binary(data["name"]) and data["icon"]
      end)
      |> Enum.reduce(%{}, fn data, mapping ->
        name = String.trim(data["name"], ":")

        case valid_emoji_icon_url(data["icon"]) do
          url when is_binary(url) -> Map.put(mapping, name, url)
          _ -> mapping
        end
      end)

    Map.put(object, "emoji", emoji)
  end

  def fix_emoji(%{"tag" => %{"type" => "Emoji", "name" => name} = tag} = object)
      when is_binary(name) do
    name = String.trim(name, ":")

    with url when is_binary(url) <- valid_emoji_icon_url(tag["icon"]) do
      Map.put(object, "emoji", %{name => url})
    else
      _ -> object
    end
  end

  def fix_emoji(object), do: object

  def fix_tag(%{"tag" => tag} = object) when is_list(tag) do
    tags =
      tag
      |> Enum.filter(fn data ->
        is_map(data) and data["type"] == "Hashtag" and is_binary(data["name"])
      end)
      |> Enum.map(fn
        %{"name" => "#" <> hashtag} -> String.downcase(hashtag)
        %{"name" => hashtag} -> String.downcase(hashtag)
      end)

    Map.put(object, "tag", tag ++ tags)
  end

  def fix_tag(%{"tag" => %{} = tag} = object) do
    object
    |> Map.put("tag", [tag])
    |> fix_tag
  end

  def fix_tag(object), do: object

  # prefer content over contentMap
  def fix_content_map(%{"content" => content} = object) when not_empty_string(content), do: object

  # content map usually only has one language so this will do for now.
  def fix_content_map(%{"contentMap" => content_map} = object) do
    content_groups = Map.to_list(content_map)
    {_, content} = Enum.at(content_groups, 0)

    Map.put(object, "content", content)
  end

  def fix_content_map(object), do: object

  defp fix_type(%{"type" => "Note", "inReplyTo" => reply_id, "name" => _} = object, options)
       when is_binary(reply_id) do
    options = Keyword.put(options, :fetch, true)

    with %Object{data: %{"type" => "Question"}} <- Object.normalize(reply_id, options) do
      Map.put(object, "type", "Answer")
    else
      _ -> object
    end
  end

  defp fix_type(object, _options), do: object

  # Reduce the object list to find the reported user.
  defp get_reported(objects) do
    Enum.reduce_while(objects, nil, fn ap_id, _ ->
      with %User{} = user <- User.get_cached_by_ap_id(ap_id) do
        {:halt, user}
      else
        _ -> {:cont, nil}
      end
    end)
  end

  defp reject_third_party_report(%User{local: false}, %User{local: false} = account) do
    {:reject, "[Transmogrifier] third-party report: #{account.ap_id}"}
  end

  defp reject_third_party_report(_, _), do: :ok

  def handle_incoming(data, options \\ []) do
    data
    |> fix_recursive(&strip_internal_fields/1)
    |> fix_recursive(&fix_type_as_string/1)
    |> handle_incoming_normalized(options)
  end

  defp fix_type_as_string(data) do
    data
    |> normalize_type()
    |> normalize_tag_types()
  end

  defp normalize_type(%{"type" => types} = data) when is_list(types) do
    type = Enum.find(types, &(&1 in @supported_types)) || Enum.find(types, &is_binary/1)

    if type, do: Map.put(data, "type", type), else: data
  end

  defp normalize_type(data), do: data

  defp normalize_tag_types(%{"tag" => tags} = data) when is_list(tags) do
    Map.put(data, "tag", Enum.map(tags, &normalize_tag_type/1))
  end

  defp normalize_tag_types(%{"tag" => tag} = data) when is_map(tag) do
    Map.put(data, "tag", normalize_tag_type(tag))
  end

  defp normalize_tag_types(data), do: data

  defp normalize_tag_type(tag) when is_map(tag), do: TagValidator.normalize(tag)
  defp normalize_tag_type(tag), do: tag

  # Flag objects are placed ahead of the ID check because Mastodon 2.8 and earlier send them
  # with nil ID.
  defp handle_incoming_normalized(
         %{"type" => "Flag", "object" => objects, "actor" => actor} = data,
         _options
       ) do
    with context <- data["context"] || Utils.generate_context_id(),
         content <- data["content"] || "",
         objects <- List.wrap(objects),
         %User{} = actor <- User.get_cached_by_ap_id(actor),
         # Reduce the object list to find the reported user.
         %User{} = account <- get_reported(objects),
         :ok <- reject_third_party_report(actor, account),
         # Remove the reported user from the object list.
         statuses <- Enum.filter(objects, fn ap_id -> ap_id != account.ap_id end) do
      %{
        actor: actor,
        context: context,
        account: account,
        statuses: statuses,
        content: content,
        additional: %{"cc" => [account.ap_id]}
      }
      |> ActivityPub.flag()
    end
  end

  # disallow objects with bogus IDs
  defp handle_incoming_normalized(%{"id" => nil}, _options), do: :error
  defp handle_incoming_normalized(%{"id" => ""}, _options), do: :error
  # length of https:// = 8, should validate better, but good enough for now.
  defp handle_incoming_normalized(%{"id" => id}, _options)
       when is_binary(id) and byte_size(id) < 8,
       do: :error

  defp handle_incoming_normalized(
         %{"type" => "Listen", "object" => %{"type" => "Audio"} = object} = data,
         options
       ) do
    actor = Containment.get_actor(data)

    data =
      Map.put(data, "actor", actor)
      |> fix_addressing

    with {:ok, %User{} = user} <- User.get_or_fetch_by_ap_id(data["actor"]) do
      reply_depth = (options[:depth] || 0) + 1
      options = Keyword.put(options, :depth, reply_depth)
      object = fix_object(object, options)

      params = %{
        to: data["to"],
        object: object,
        actor: user,
        context: nil,
        local: false,
        published: data["published"],
        additional: Map.take(data, ["cc", "id"])
      }

      ActivityPub.listen(params)
    else
      _e -> :error
    end
  end

  @misskey_reactions %{
    "like" => "👍",
    "love" => "❤️",
    "laugh" => "😆",
    "hmm" => "🤔",
    "surprise" => "😮",
    "congrats" => "🎉",
    "angry" => "💢",
    "confused" => "😥",
    "rip" => "😇",
    "pudding" => "🍮",
    "star" => "⭐"
  }

  # Rewrite misskey likes into EmojiReacts
  defp handle_incoming_normalized(
         %{
           "type" => "Like",
           "content" => content
         } = data,
         options
       )
       when is_binary(content) do
    data
    |> Map.put("type", "EmojiReact")
    |> handle_incoming_normalized(options)
  end

  defp handle_incoming_normalized(
         %{
           "type" => "Like",
           "_misskey_reaction" => reaction
         } = data,
         options
       ) do
    data
    |> Map.put("content", @misskey_reactions[reaction] || reaction)
    |> handle_incoming_normalized(options)
  end

  defp handle_incoming_normalized(
         %{"type" => "Create", "object" => %{"type" => objtype, "id" => obj_id}} = data,
         options
       )
       when objtype in ~w{Question Answer ChatMessage Audio Video Event Article Note Page Image ActorStatus} do
    fetch_options = Keyword.put(options, :depth, (options[:depth] || 0) + 1)

    object =
      data["object"]
      |> strip_internal_fields()
      |> fix_type(fetch_options)
      |> fix_in_reply_to(fetch_options)
      |> fix_quote_url_and_maybe_fetch(fetch_options)

    data = Map.put(data, "object", object)
    options = Keyword.put(options, :local, false)

    with {:ok, %User{}} <- ObjectValidator.fetch_actor(data),
         nil <- Activity.get_create_by_object_ap_id(obj_id),
         {:ok, activity, _} <- Pipeline.common_pipeline(data, options) do
      {:ok, activity}
    else
      %Activity{} = activity -> {:ok, activity}
      e -> e
    end
  end

  defp handle_incoming_normalized(%{"type" => type} = data, _options)
       when type in ~w{Like EmojiReact Announce Add} do
    with :ok <- ObjectValidator.fetch_actor_and_object(data),
         {:ok, activity, _meta} <-
           Pipeline.common_pipeline(data, local: false) do
      {:ok, activity}
    else
      e -> {:error, e}
    end
  end

  defp handle_incoming_normalized(%{"type" => "Remove", "object" => object_ap_id} = data, options)
       when is_binary(object_ap_id) do
    with {:ok, %User{}} <- ObjectValidator.fetch_actor(data),
         %Object{} = object <- Object.normalize(object_ap_id) do
      # Smithereen does not implement statusHistory nor Remove(ActorStatus),
      # so rewrite the Activity to Delete, which has the same side-effects in this scenario.
      case object.data["type"] do
        "ActorStatus" ->
          data
          |> Map.replace("type", "Delete")
          |> handle_incoming_normalized(options)

        _ ->
          with {:ok, activity, _meta} <-
                 Pipeline.common_pipeline(data, local: false) do
            {:ok, activity}
          else
            e -> {:error, e}
          end
      end
    else
      e -> {:error, e}
    end
  end

  defp handle_incoming_normalized(
         %{"type" => type} = data,
         _options
       )
       when type in ~w{Update Block Follow Accept Reject} do
    fixed_obj = maybe_fix_object(data["object"])
    data = if fixed_obj != nil, do: %{data | "object" => fixed_obj}, else: data

    with {:ok, %User{}} <- ObjectValidator.fetch_actor(data),
         {:ok, activity, _} <-
           Pipeline.common_pipeline(data, local: false) do
      {:ok, activity}
    end
  end

  defp handle_incoming_normalized(
         %{"type" => "Delete"} = data,
         _options
       ) do
    with {:ok, activity, _} <-
           Pipeline.common_pipeline(data, local: false) do
      {:ok, activity}
    else
      {:error, {:validate, _}} = e ->
        # Check if we have a create activity for this
        with {:ok, object_id} <- ObjectValidators.ObjectID.cast(data["object"]),
             %Activity{data: %{"actor" => actor}} <-
               Activity.create_by_object_ap_id(object_id) |> Repo.one(),
             # We have one, insert a tombstone and retry
             {:ok, tombstone_data, _} <- Builder.tombstone(actor, object_id),
             {:ok, _tombstone} <- Object.create(tombstone_data) do
          handle_incoming(data)
        else
          _ -> e
        end

      e ->
        {:error, e}
    end
  end

  defp handle_incoming_normalized(
         %{
           "type" => "Undo",
           "object" => %{"type" => "Follow", "object" => followed},
           "actor" => follower,
           "id" => id
         } = _data,
         _options
       ) do
    with %User{local: true} = followed <- User.get_cached_by_ap_id(followed),
         {:ok, %User{} = follower} <- User.get_or_fetch_by_ap_id(follower),
         {:ok, activity} <- ActivityPub.unfollow(follower, followed, id, false) do
      User.unfollow(follower, followed)
      {:ok, activity}
    else
      _e -> :error
    end
  end

  defp handle_incoming_normalized(
         %{
           "type" => "Undo",
           "object" => %{"type" => type}
         } = data,
         _options
       )
       when type in ["Like", "EmojiReact", "Announce", "Block"] do
    with {:ok, activity, _} <- Pipeline.common_pipeline(data, local: false) do
      {:ok, activity}
    end
  end

  # For Undos that don't have the complete object attached, try to find it in our database.
  defp handle_incoming_normalized(
         %{
           "type" => "Undo",
           "object" => object
         } = activity,
         options
       )
       when is_binary(object) do
    with %Activity{data: data} <- Activity.get_by_ap_id(object) do
      activity
      |> Map.put("object", data)
      |> handle_incoming_normalized(options)
    else
      _e -> :error
    end
  end

  defp handle_incoming_normalized(
         %{
           "type" => "Move",
           "actor" => origin_actor,
           "object" => origin_actor,
           "target" => target_actor
         } = data,
         _options
       ) do
    with %User{} = origin_user <- User.get_cached_by_ap_id(origin_actor),
         {:ok, %User{} = target_user} <- User.get_or_fetch_by_ap_id(target_actor),
         {:ok, %User{} = target_user} <- refetch_unless_aliased(target_user, origin_actor) do
      ActivityPub.move(origin_user, target_user, false, data["id"])
    else
      _e -> :error
    end
  end

  # Rewrite dislikes into the thumbs down emoji
  defp handle_incoming_normalized(%{"type" => "Dislike"} = data, options) do
    data
    |> Map.put("type", "EmojiReact")
    |> Map.put("content", "👎")
    |> handle_incoming_normalized(options)
  end

  defp handle_incoming_normalized(
         %{"type" => "Undo", "object" => %{"type" => "Dislike"}} = data,
         options
       ) do
    data
    |> put_in(["object", "type"], "EmojiReact")
    |> put_in(["object", "content"], "👎")
    |> handle_incoming_normalized(options)
  end

  defp handle_incoming_normalized(_, _), do: :error

  @spec get_obj_helper(String.t(), Keyword.t()) :: {:ok, Object.t()} | nil
  def get_obj_helper(id, options \\ []) do
    options = Keyword.put(options, :fetch, true)

    case Object.normalize(id, options) do
      %Object{} = object -> {:ok, object}
      _ -> nil
    end
  end

  @spec get_embedded_obj_helper(String.t() | Object.t(), User.t()) :: {:ok, Object.t()} | nil
  def get_embedded_obj_helper(%{"attributedTo" => attributed_to, "id" => object_id} = data, %User{
        ap_id: ap_id
      })
      when attributed_to == ap_id do
    with {:ok, activity} <-
           handle_incoming(%{
             "type" => "Create",
             "to" => data["to"],
             "cc" => data["cc"],
             "actor" => attributed_to,
             "object" => data
           }) do
      {:ok, Object.normalize(activity, fetch: false)}
    else
      _ -> get_obj_helper(object_id)
    end
  end

  def get_embedded_obj_helper(object_id, _) do
    get_obj_helper(object_id)
  end

  def set_reply_to_uri(%{"inReplyTo" => in_reply_to} = object) when is_binary(in_reply_to) do
    with false <- String.starts_with?(in_reply_to, "http"),
         {:ok, %{data: replied_to_object}} <- get_obj_helper(in_reply_to) do
      Map.put(object, "inReplyTo", replied_to_object["external_url"] || in_reply_to)
    else
      _e -> object
    end
  end

  def set_reply_to_uri(obj), do: obj

  @doc """
  Fedibird compatibility
  https://github.com/fedibird/mastodon/commit/dbd7ae6cf58a92ec67c512296b4daaea0d01e6ac
  """
  def set_quote_url(%{"quoteUrl" => quote_url} = object) when is_binary(quote_url) do
    Map.put(object, "quoteUri", quote_url)
  end

  def set_quote_url(obj), do: obj

  @doc """
  Inline first page of the `replies` collection,
  containing any replies in chronological order.
  """
  def set_replies(%{"type" => type} = obj_data)
      when type in Pleroma.Constants.status_object_types() do
    with obj_ap_id when is_binary(obj_ap_id) <- obj_data["id"],
         limit when limit > 0 <-
           Pleroma.Config.get([:activitypub, :note_replies_output_limit], 0),
         collection <-
           Pleroma.Web.ActivityPub.ObjectView.render("object_replies.json", %{
             render_params: %{object_ap_id: obj_data["id"], limit: limit, skip_ap_ctx: true}
           }) do
      Map.put(obj_data, "replies", collection)
    else
      0 -> Map.put(obj_data, "replies", obj_data["id"] <> "/replies")
      _ -> obj_data
    end
  end

  def set_replies(obj_data), do: obj_data

  defp set_voters_count(%{"voters" => [_ | _] = voters} = obj) do
    Map.merge(obj, %{"votersCount" => length(voters)})
  end

  defp set_voters_count(obj), do: obj

  # Prepares and sanitizes the object for federation.
  def prepare_object(object) do
    object
    |> add_hashtags
    |> add_mention_tags
    |> add_emoji_tags
    |> add_attributed_to
    |> prepare_attachments
    |> set_conversation
    |> set_reply_to_uri
    |> set_quote_url
    |> set_replies
    |> set_voters_count
    |> CommonFixes.maybe_add_content_map()
    |> strip_internal_fields
    |> strip_internal_tags
    |> set_type
    |> maybe_process_history
  end

  defp maybe_process_history(%{"formerRepresentations" => %{"orderedItems" => history}} = object) do
    processed_history =
      Enum.map(
        history,
        fn
          item when is_map(item) -> prepare_object(item)
          item -> item
        end
      )

    put_in(object, ["formerRepresentations", "orderedItems"], processed_history)
  end

  defp maybe_process_history(object) do
    object
  end

  #  @doc
  #  """
  #  internal -> Mastodon
  #  """

  def prepare_activity(%{"type" => activity_type, "object" => object_id} = data)
      when activity_type in ["Create", "Listen"] do
    object =
      object_id
      |> Object.normalize(fetch: false)
      |> Map.get(:data)

    data =
      data
      |> Map.put("object", prepare_object(object))
      |> Map.merge(Utils.make_json_ld_header(object))
      |> Map.delete("bcc")

    {:ok, data}
  end

  def prepare_activity(%{"type" => "Update", "object" => %{"type" => objtype} = object} = data)
      when objtype in Pleroma.Constants.updatable_object_types() do
    data =
      data
      |> Map.put("object", prepare_object(object))
      |> Map.merge(Utils.make_json_ld_header(object))
      |> Map.delete("bcc")

    {:ok, data}
  end

  def prepare_activity(%{"type" => "Update", "object" => %{"type" => objtype} = object} = data)
      when objtype in Pleroma.Constants.actor_types() do
    object =
      object
      |> maybe_fix_user_object()
      |> strip_internal_fields()

    data =
      data
      |> Map.put("object", object)
      |> strip_internal_fields()
      |> Map.merge(Utils.make_json_ld_header(object))
      |> Map.delete("bcc")

    {:ok, data}
  end

  def prepare_activity(%{"type" => "Update", "object" => %{}} = data) do
    raise "Requested to serve an Update for non-updateable object type:  #{inspect(data)}"
  end

  def prepare_activity(%{"type" => "Announce", "actor" => ap_id, "object" => object_id} = data) do
    object =
      object_id
      |> Object.normalize(fetch: false)

    data =
      if Visibility.private?(object) && object.data["actor"] == ap_id do
        data |> Map.put("object", object |> Map.get(:data) |> prepare_object)
      else
        data |> maybe_fix_object_url
      end

    data =
      data
      |> strip_internal_fields
      |> Map.merge(Utils.make_json_ld_header())
      |> Map.delete("bcc")

    {:ok, data}
  end

  # Mastodon Accept/Reject requires a non-normalized object containing the actor URIs,
  # because of course it does.
  def prepare_activity(%{"type" => "Accept"} = data) do
    with follow_activity <- Activity.normalize(data["object"]) do
      object = %{
        "actor" => follow_activity.actor,
        "object" => follow_activity.data["object"],
        "id" => follow_activity.data["id"],
        "type" => "Follow"
      }

      data =
        data
        |> Map.put("object", object)
        |> Map.merge(Utils.make_json_ld_header())

      {:ok, data}
    end
  end

  def prepare_activity(%{"type" => "Reject"} = data) do
    with follow_activity <- Activity.normalize(data["object"]) do
      object = %{
        "actor" => follow_activity.actor,
        "object" => follow_activity.data["object"],
        "id" => follow_activity.data["id"],
        "type" => "Follow"
      }

      data =
        data
        |> Map.put("object", object)
        |> Map.merge(Utils.make_json_ld_header())

      {:ok, data}
    end
  end

  def prepare_activity(%{"type" => "Flag"} = data) do
    with {:ok, stripped_activity} <- Utils.strip_report_status_data(data),
         stripped_activity <- Utils.maybe_anonymize_reporter(stripped_activity),
         stripped_activity <- Map.merge(stripped_activity, Utils.make_json_ld_header()) do
      {:ok, stripped_activity}
    end
  end

  def prepare_activity(%{"type" => _type} = data) do
    data =
      data
      |> strip_internal_fields
      |> maybe_fix_object_url
      |> Map.merge(Utils.make_json_ld_header(data))

    {:ok, data}
  end

  def maybe_fix_object_url(%{"object" => object} = data) when is_binary(object) do
    with false <- String.starts_with?(object, "http"),
         {:fetch, {:ok, relative_object}} <- {:fetch, get_obj_helper(object)},
         %{data: %{"external_url" => external_url}} when not is_nil(external_url) <-
           relative_object do
      Map.put(data, "object", external_url)
    else
      {:fetch, _} ->
        data

      _ ->
        data
    end
  end

  def maybe_fix_object_url(data), do: data

  def add_hashtags(object) do
    tags =
      (object["tag"] || [])
      |> Enum.map(fn
        # Expand internal representation tags into AS2 tags.
        tag when is_binary(tag) ->
          %{
            "href" => Pleroma.Web.Endpoint.url() <> "/tags/#{tag}",
            "name" => "##{tag}",
            "type" => "Hashtag"
          }

        # Do not process tags which are already AS2 tag objects.
        tag when is_map(tag) ->
          tag
      end)

    Map.put(object, "tag", tags)
  end

  # TODO These should be added on our side on insertion, it doesn't make much
  # sense to regenerate these all the time
  def add_mention_tags(object) do
    to = object["to"] || []
    cc = object["cc"] || []
    mentioned = User.get_users_from_set(to ++ cc, local_only: false)

    mentions = Enum.map(mentioned, &build_mention_tag/1)

    tags = object["tag"] || []
    Map.put(object, "tag", tags ++ mentions)
  end

  defp build_mention_tag(%{ap_id: ap_id, nickname: nickname} = _) do
    %{"type" => "Mention", "href" => ap_id, "name" => "@#{nickname}"}
  end

  def take_emoji_tags(%User{emoji: emoji}) do
    emoji
    |> Map.to_list()
    |> Enum.map(&Emoji.build_emoji_tag/1)
  end

  # TODO: we should probably send mtime instead of unix epoch time for updated
  def add_emoji_tags(%{"emoji" => emoji} = object) do
    tags = object["tag"] || []

    out = Enum.map(emoji, &Emoji.build_emoji_tag/1)

    Map.put(object, "tag", tags ++ out)
  end

  def add_emoji_tags(object), do: object

  def set_conversation(object) do
    Map.put(object, "conversation", object["context"])
  end

  def set_type(%{"type" => "Answer"} = object) do
    Map.put(object, "type", "Note")
  end

  def set_type(object), do: object

  def add_attributed_to(object) do
    attributed_to = object["attributedTo"] || object["actor"]
    Map.put(object, "attributedTo", attributed_to)
  end

  # TODO: Revisit this
  def prepare_attachments(%{"type" => "ChatMessage"} = object), do: object

  def prepare_attachments(object) do
    attachments =
      object
      |> Map.get("attachment", [])
      |> Enum.map(fn data ->
        [%{"mediaType" => media_type, "href" => href} = url | _] = data["url"]

        %{
          "url" => href,
          "mediaType" => media_type,
          "name" => data["name"],
          "type" => "Document"
        }
        |> Maps.put_if_present("width", url["width"])
        |> Maps.put_if_present("height", url["height"])
        |> Maps.put_if_present("blurhash", data["blurhash"])
      end)

    Map.put(object, "attachment", attachments)
  end

  def strip_internal_fields(object) do
    Map.drop(object, Pleroma.Constants.object_internal_fields())
  end

  defp strip_internal_tags(%{"tag" => tags} = object) do
    tags = Enum.filter(tags, fn x -> is_map(x) end)

    Map.put(object, "tag", tags)
  end

  defp strip_internal_tags(object), do: object

  def maybe_fix_user_url(%{"url" => url} = data) when is_map(url) do
    Map.put(data, "url", url["href"])
  end

  def maybe_fix_user_url(data), do: data

  def maybe_fix_user_object(data), do: maybe_fix_user_url(data)

  # A Move usually follows right after the alias was added, which the cached
  # remote target may not have yet.
  defp refetch_unless_aliased(%User{} = target, origin_ap_id, refetch? \\ true) do
    cond do
      origin_ap_id in target.also_known_as ->
        {:ok, target}

      refetch? and not target.local ->
        with {:ok, %User{} = target} <- User.fetch_by_ap_id(target.ap_id),
             do: refetch_unless_aliased(target, origin_ap_id, false)

      true ->
        :error
    end
  end
end
