# Pleroma: A lightweight social networking server
# Copyright © 2017-2022 Pleroma Authors <https://pleroma.social/>
# SPDX-License-Identifier: AGPL-3.0-only

defmodule Pleroma.Repo.Migrations.AddUsersPinnedObjectsIndex do
  use Ecto.Migration

  @disable_ddl_transaction true
  @disable_migration_lock true

  # Retention looks up whether a post is pinned (`pinned_objects ? <ap id>`).
  def change do
    create_if_not_exists(
      index(:users, [:pinned_objects],
        name: :users_pinned_objects_index,
        using: :gin,
        concurrently: true
      )
    )
  end
end
