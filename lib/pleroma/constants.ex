# Pleroma: A lightweight social networking server
# Copyright © 2017-2022 Pleroma Authors <https://pleroma.social/>
# SPDX-License-Identifier: AGPL-3.0-only

defmodule Pleroma.Constants do
  use Const

  const(as_public, do: "https://www.w3.org/ns/activitystreams#Public")

  const(object_internal_fields,
    do: [
      "reactions",
      "reaction_count",
      "likes",
      "like_count",
      "announcements",
      "announcement_count",
      "emoji",
      "context_id",
      "deleted_activity_id",
      "pleroma_internal",
      "generator",
      "rules",
      "language",
      "voters",
      "assigned_account"
    ]
  )

  const(static_only_files,
    do:
      ~w(index.html robots.txt static static-fe finmoji emoji packs sounds images instance sw.js sw-pleroma.js schemas doc embed.js embed.css)
  )

  const(status_updatable_fields,
    do: [
      "source",
      "tag",
      "updated",
      "emoji",
      "content",
      "contentMap",
      "summary",
      "sensitive",
      "attachment",
      "generator",
      "language"
    ]
  )

  const(status_object_types,
    do: [
      "Note",
      "Question",
      "Audio",
      "Video",
      "Event",
      "Article",
      "Page"
    ]
  )

  const(updatable_object_types,
    do: [
      "Note",
      "Question",
      "Audio",
      "Video",
      "Event",
      "Article",
      "Page"
    ]
  )

  const(actor_types,
    do: [
      "Application",
      "Group",
      "Organization",
      "Person",
      "Service"
    ]
  )

  const(allowed_user_actor_types,
    do: [
      "Person",
      "Service",
      "Group"
    ]
  )

  const(activity_types,
    do: [
      "Block",
      "Create",
      "Update",
      "Delete",
      "Follow",
      "Accept",
      "Reject",
      "Add",
      "Remove",
      "Like",
      "Dislike",
      "Announce",
      "Undo",
      "Flag",
      "EmojiReact",
      "Listen",
      "Move"
    ]
  )

  const(allowed_activity_types_from_strangers,
    do: [
      "Block",
      "Create",
      "Flag",
      "Follow",
      "Like",
      "Dislike",
      "EmojiReact",
      "Announce"
    ]
  )

  # Activity types that may carry a thread's context. Pleroma.Retention
  # restricts its per-thread lookups to these, so they use the (type, context) index.
  #
  # Invariant: every type that *adopts* another activity's context must be
  # listed, or its thread's local anchors become invisible to the walk and the
  # thread gets evicted. Today only Create, Announce, Like and EmojiReact do
  # (see Pleroma.Web.ActivityPub.Builder), and EmojiReaction, the name
  # EmojiReact had in older data. The others carry a context of their own (or
  # did in older data) and are listed so they get evicted rather than left
  # behind. The regression test "keeps threads anchored by each local
  # interaction type" guards this.
  const(context_activity_types,
    do: ~w[Create Announce Like EmojiReact EmojiReaction Update Delete Undo Flag Listen Move]
  )

  const(object_types,
    do: ~w[Event Question Answer Audio Video Image Article Note Page ChatMessage]
  )

  # basic regex, just there to weed out potential mistakes
  # https://datatracker.ietf.org/doc/html/rfc2045#section-5.1
  const(mime_regex,
    do: ~r/^[^[:cntrl:] ()<>@,;:\\"\/\[\]?=]+\/[^[:cntrl:] ()<>@,;:\\"\/\[\]?=]+(; .*)?$/
  )

  # List of allowed chars in the path segment of a URI
  # unreserved, sub-delims, ":", "@" and "/" allowed as the separator in path
  # https://datatracker.ietf.org/doc/html/rfc3986
  const(uri_path_allowed_reserved_chars,
    do: ~c"!$&'()*+,;=/:@"
  )

  const(upload_object_types, do: ["Document", "Image"])

  const(activity_json_canonical_mime_type,
    do: "application/ld+json; profile=\"https://www.w3.org/ns/activitystreams\""
  )

  const(activity_json_mime_types,
    do: [
      "application/ld+json; profile=\"https://www.w3.org/ns/activitystreams\"",
      "application/activity+json"
    ]
  )

  const(public_streams,
    do: ["public", "public:local", "public:media", "public:local:media"]
  )
end
