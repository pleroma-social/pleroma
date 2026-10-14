# Pleroma: A lightweight social networking server
# Copyright © 2017-2022 Pleroma Authors <https://pleroma.social/>
# SPDX-License-Identifier: AGPL-3.0-only

defmodule Pleroma.Repo.Migrations.AddUsersPinnedIndex do
  use Ecto.Migration

  @disable_ddl_transaction true
  @disable_migration_lock true

  # Retention reads the pinned post ids of the few users that have any.
  def change do
    create_if_not_exists(
      index(:users, [:id],
        name: :users_with_pinned_objects_index,
        where: "pinned_objects <> '{}'::jsonb",
        concurrently: true
      )
    )
  end
end
