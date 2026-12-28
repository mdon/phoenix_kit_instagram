defmodule PhoenixKitInstagram.Migrations do
  @moduledoc """
  Versioned migration coordinator for `phoenix_kit_instagram`, returned from
  `PhoenixKitInstagram.migration_module/0`.

  `mix phoenix_kit.update` compares `migrated_version_runtime/1` (what the
  database has) with `current_version/0` (what this code needs) and, when
  behind, generates a host migration that calls `up/1`. The version is a
  `COMMENT ON TABLE` on `phoenix_kit_instagram_accounts`, the pattern of
  `phoenix_kit_boards`.

  Versions:

    * `0` — not installed
    * `1` — accounts, posts, media and fetches
    * `2` — each account's media folder
    * `3` — profile details, per-account options, engagement, daily stats
    * `4` — posts and media unique per account (a post two followed
      accounts share is stored for both), resumable paging, bigger counters,
      a feed index
    * `5` — how far the newest posts were read (`synced_until`), a `hidden`
      flag the host sets, and when a post was first left incomplete

  Rolling back drops what the later versions added, data included.
  """

  use Ecto.Migration

  alias PhoenixKit.Migrations.Postgres.Helpers

  @current_version 6
  @default_prefix "public"
  @version_table "phoenix_kit_instagram_accounts"

  @doc "The version this code expects the schema to be at."
  @spec current_version() :: pos_integer()
  def current_version, do: @current_version

  @doc "Migrate up to (and including) the target version. Migration context only."
  @spec up(keyword()) :: :ok
  def up(opts \\ []) do
    opts = with_defaults(opts, @current_version)
    # Run what earlier calls in the same migration queued before reading.
    flush()
    installed = read_version(repo(), opts.escaped_prefix)

    if installed < opts.version do
      Enum.each((installed + 1)..opts.version//1, &step(&1, :up, opts.prefix))
      record_version(opts.prefix, opts.version)
    end

    :ok
  end

  @doc "Roll back. Migration context only."
  @spec down(keyword()) :: :ok
  def down(opts \\ []) do
    opts = with_defaults(opts, 0)
    flush()
    installed = read_version(repo(), opts.escaped_prefix)

    # Only ever downwards, and the stamp is the version actually reached.
    if installed > opts.version do
      Enum.each(installed..(opts.version + 1)//-1, &step(&1, :down, opts.prefix))
      if opts.version > 0, do: record_version(opts.prefix, opts.version)
    end

    :ok
  end

  @doc "The installed version, read through PhoenixKit's repo (for Mix tasks)."
  @spec migrated_version_runtime(keyword()) :: non_neg_integer()
  def migrated_version_runtime(opts \\ []) do
    opts = with_defaults(opts, @current_version)
    read_version(PhoenixKit.RepoHelper.repo(), opts.escaped_prefix)
  rescue
    _ -> 0
  end

  # ── v1 ──────────────────────────────────────────────────────────────────

  defp step(1, :up, prefix) do
    create_if_not_exists table(:phoenix_kit_instagram_accounts,
                           primary_key: false,
                           prefix: prefix
                         ) do
      add(:uuid, :uuid,
        primary_key: true,
        null: false,
        default: fragment(Helpers.uuid_v7_call(prefix))
      )

      add(:username, :string, null: false)
      add(:instagram_id, :string)
      add(:full_name, :string)
      add(:is_private, :boolean, null: false, default: false)
      # active | paused | failing | gone
      add(:status, :string, null: false, default: "active")
      # Free text the host application may use to say whose account this is.
      add(:owner_ref, :string)
      add(:profile_picture_file_uuid, :uuid)
      add(:profile_picture_id, :string)
      add(:next_check_at, :utc_datetime)
      add(:last_checked_at, :utc_datetime)
      add(:last_success_at, :utc_datetime)
      add(:failure_count, :integer, null: false, default: 0)
      add(:last_error, :text)
      add(:media_count, :integer, null: false, default: 0)
      timestamps(type: :utc_datetime)
    end

    execute("""
    CREATE UNIQUE INDEX IF NOT EXISTS phoenix_kit_instagram_accounts_username_index
    ON #{Helpers.qualify_table("phoenix_kit_instagram_accounts", prefix)} (lower(username))
    """)

    create_if_not_exists(index(:phoenix_kit_instagram_accounts, [:instagram_id], prefix: prefix))

    create_if_not_exists(
      index(:phoenix_kit_instagram_accounts, [:status, :next_check_at], prefix: prefix)
    )

    create_if_not_exists(index(:phoenix_kit_instagram_accounts, [:owner_ref], prefix: prefix))

    create_if_not_exists table(:phoenix_kit_instagram_posts, primary_key: false, prefix: prefix) do
      add(:uuid, :uuid,
        primary_key: true,
        null: false,
        default: fragment(Helpers.uuid_v7_call(prefix))
      )

      add(
        :account_uuid,
        references(:phoenix_kit_instagram_accounts,
          column: :uuid,
          type: :uuid,
          on_delete: :delete_all,
          prefix: prefix
        ),
        null: false
      )

      add(:instagram_id, :string, null: false)
      add(:shortcode, :string)
      # photo | video | carousel
      add(:kind, :string, null: false)
      add(:taken_at, :utc_datetime)
      add(:caption, :text)
      add(:frames_expected, :integer, null: false, default: 1)
      timestamps(type: :utc_datetime)
    end

    create_if_not_exists(
      unique_index(:phoenix_kit_instagram_posts, [:instagram_id], prefix: prefix)
    )

    create_if_not_exists(
      index(:phoenix_kit_instagram_posts, [:account_uuid, :taken_at], prefix: prefix)
    )

    create_if_not_exists(index(:phoenix_kit_instagram_posts, [:shortcode], prefix: prefix))

    create_if_not_exists table(:phoenix_kit_instagram_media, primary_key: false, prefix: prefix) do
      add(:uuid, :uuid,
        primary_key: true,
        null: false,
        default: fragment(Helpers.uuid_v7_call(prefix))
      )

      add(
        :post_uuid,
        references(:phoenix_kit_instagram_posts,
          column: :uuid,
          type: :uuid,
          on_delete: :delete_all,
          prefix: prefix
        ),
        null: false
      )

      add(
        :account_uuid,
        references(:phoenix_kit_instagram_accounts,
          column: :uuid,
          type: :uuid,
          on_delete: :delete_all,
          prefix: prefix
        ),
        null: false
      )

      add(:instagram_id, :string, null: false)
      add(:position, :integer, null: false, default: 1)
      # photo | video
      add(:kind, :string, null: false)
      add(:taken_at, :utc_datetime)
      add(:alt_text, :text)
      # A carousel frame's own caption ("multiple captions"); nil otherwise.
      add(:caption, :text)
      add(:width, :integer)
      add(:height, :integer)
      add(:duration_ms, :integer)
      add(:file_uuid, :uuid)
      add(:poster_file_uuid, :uuid)
      timestamps(type: :utc_datetime)
    end

    create_if_not_exists(
      unique_index(:phoenix_kit_instagram_media, [:instagram_id], prefix: prefix)
    )

    create_if_not_exists(
      index(:phoenix_kit_instagram_media, [:account_uuid, :taken_at], prefix: prefix)
    )

    create_if_not_exists(
      index(:phoenix_kit_instagram_media, [:post_uuid, :position], prefix: prefix)
    )

    create_if_not_exists(index(:phoenix_kit_instagram_media, [:file_uuid], prefix: prefix))
    create_if_not_exists(index(:phoenix_kit_instagram_media, [:poster_file_uuid], prefix: prefix))

    create_if_not_exists table(:phoenix_kit_instagram_fetches, primary_key: false, prefix: prefix) do
      add(:uuid, :uuid,
        primary_key: true,
        null: false,
        default: fragment(Helpers.uuid_v7_call(prefix))
      )

      add(
        :account_uuid,
        references(:phoenix_kit_instagram_accounts,
          column: :uuid,
          type: :uuid,
          on_delete: :nilify_all,
          prefix: prefix
        )
      )

      # account | post
      add(:kind, :string, null: false)
      add(:username, :string)
      add(:started_at, :utc_datetime_usec, null: false)
      add(:finished_at, :utc_datetime_usec)
      # ok | error | skipped
      add(:result, :string, null: false)
      add(:new_posts, :integer, null: false, default: 0)
      add(:new_media, :integer, null: false, default: 0)
      add(:api_calls, :integer, null: false, default: 0)
      add(:error, :text)
      add(:inserted_at, :utc_datetime, null: false, default: fragment("now()"))
    end

    create_if_not_exists(index(:phoenix_kit_instagram_fetches, [:started_at], prefix: prefix))

    create_if_not_exists(
      index(:phoenix_kit_instagram_fetches, [:account_uuid, :started_at], prefix: prefix)
    )
  end

  # V3: profile details and per-account options on accounts; engagement,
  # location, people and the raw answer on posts; a daily row of follower
  # numbers per account.
  defp step(3, :up, prefix) do
    alter table(:phoenix_kit_instagram_accounts, prefix: prefix) do
      add_if_not_exists(:biography, :text)
      add_if_not_exists(:external_url, :text)
      add_if_not_exists(:is_verified, :boolean, null: false, default: false)
      add_if_not_exists(:category, :string)
      add_if_not_exists(:follower_count, :integer)
      add_if_not_exists(:following_count, :integer)
      add_if_not_exists(:posts_count, :integer)
      # Per-account options; nil = the module setting.
      add_if_not_exists(:kinds, :string)
      add_if_not_exists(:interval_hours, :integer)
      add_if_not_exists(:store_files, :boolean, null: false, default: true)
      # Who paused it: "staff" or "owner" (the host app, e.g. a profile unpublished).
      add_if_not_exists(:paused_by, :string)
    end

    alter table(:phoenix_kit_instagram_posts, prefix: prefix) do
      add_if_not_exists(:like_count, :integer)
      add_if_not_exists(:comment_count, :integer)
      add_if_not_exists(:view_count, :integer)
      add_if_not_exists(:location_name, :string)
      add_if_not_exists(:location_lat, :float)
      add_if_not_exists(:location_lng, :float)
      add_if_not_exists(:mentions, {:array, :string}, null: false, default: [])
      add_if_not_exists(:hashtags, {:array, :string}, null: false, default: [])
      add_if_not_exists(:tagged, {:array, :string}, null: false, default: [])
      add_if_not_exists(:coauthors, {:array, :string}, null: false, default: [])
      add_if_not_exists(:raw, :map)
      add_if_not_exists(:metrics_at, :utc_datetime)
    end

    create_if_not_exists(
      index(:phoenix_kit_instagram_posts, [:hashtags], using: "GIN", prefix: prefix)
    )

    create_if_not_exists(
      index(:phoenix_kit_instagram_posts, [:mentions], using: "GIN", prefix: prefix)
    )

    create_if_not_exists table(:phoenix_kit_instagram_account_stats,
                           primary_key: false,
                           prefix: prefix
                         ) do
      add(
        :account_uuid,
        references(:phoenix_kit_instagram_accounts,
          column: :uuid,
          type: :uuid,
          on_delete: :delete_all,
          prefix: prefix
        ),
        null: false
      )

      add(:on, :date, null: false)
      add(:follower_count, :integer)
      add(:following_count, :integer)
      add(:posts_count, :integer)
    end

    create_if_not_exists(
      unique_index(:phoenix_kit_instagram_account_stats, [:account_uuid, :on], prefix: prefix)
    )
  end

  defp step(3, :down, prefix) do
    drop_if_exists(table(:phoenix_kit_instagram_account_stats, prefix: prefix))

    alter table(:phoenix_kit_instagram_posts, prefix: prefix) do
      for c <- ~w(like_count comment_count view_count location_name location_lat location_lng
                  mentions hashtags tagged coauthors raw metrics_at)a,
          do: remove_if_exists(c, :string)
    end

    alter table(:phoenix_kit_instagram_accounts, prefix: prefix) do
      for c <- ~w(biography external_url is_verified category follower_count following_count
                  posts_count kinds interval_hours store_files paused_by)a,
          do: remove_if_exists(c, :string)
    end
  end

  # V4: a post (or frame) is unique per account, not across all of them: a
  # post two followed accounts share (a collab, a coauthor) belongs to both.
  # Paging left unfinished is kept to resume. Engagement and follower counts
  # outgrow a 32-bit integer on big accounts. A global feed index.
  defp step(4, :up, prefix) do
    for t <- [:phoenix_kit_instagram_posts, :phoenix_kit_instagram_media] do
      drop_if_exists(index(t, [:instagram_id], prefix: prefix))

      create_if_not_exists(
        unique_index(t, [:account_uuid, :instagram_id],
          prefix: prefix,
          name: "#{t}_account_instagram_id_index"
        )
      )

      create_if_not_exists(
        index(t, [:instagram_id], prefix: prefix, name: "#{t}_instagram_id_lookup_index")
      )
    end

    alter table(:phoenix_kit_instagram_accounts, prefix: prefix) do
      # Cursors of pages not reached yet, newest gap first.
      add_if_not_exists(:backfill_cursors, {:array, :text}, null: false, default: [])
      modify(:follower_count, :bigint)
      modify(:following_count, :bigint)
      modify(:posts_count, :bigint)
    end

    alter table(:phoenix_kit_instagram_posts, prefix: prefix) do
      modify(:like_count, :bigint)
      modify(:comment_count, :bigint)
      modify(:view_count, :bigint)
    end

    alter table(:phoenix_kit_instagram_account_stats, prefix: prefix) do
      modify(:follower_count, :bigint)
      modify(:following_count, :bigint)
      modify(:posts_count, :bigint)
    end

    execute("""
    CREATE INDEX IF NOT EXISTS phoenix_kit_instagram_posts_feed_index
    ON #{Helpers.qualify_table("phoenix_kit_instagram_posts", prefix)}
    (taken_at DESC NULLS LAST, inserted_at DESC, uuid DESC)
    """)
  end

  # V5: the paging boundary (`synced_until`: the newest post date a visit
  # has read from the top of the feed; a post fetched by URL doesn't move
  # it), `hidden` (the host doesn't show this account: an unpublished owner,
  # an old handle) and `incomplete_since` on posts (frames still missing).
  defp step(5, :up, prefix) do
    alter table(:phoenix_kit_instagram_accounts, prefix: prefix) do
      add_if_not_exists(:synced_until, :utc_datetime)
      add_if_not_exists(:hidden, :boolean, null: false, default: false)
    end

    alter table(:phoenix_kit_instagram_posts, prefix: prefix) do
      add_if_not_exists(:incomplete_since, :utc_datetime)
    end

    execute("""
    UPDATE #{Helpers.qualify_table("phoenix_kit_instagram_accounts", prefix)}
    SET hidden = true WHERE status = 'paused' AND paused_by = 'owner'
    """)

    # What was read before is covered: the newest stored date per account.
    execute("""
    UPDATE #{Helpers.qualify_table("phoenix_kit_instagram_accounts", prefix)} a
    SET synced_until = p.newest
    FROM (SELECT account_uuid, max(taken_at) AS newest
          FROM #{Helpers.qualify_table("phoenix_kit_instagram_posts", prefix)}
          GROUP BY account_uuid) p
    WHERE p.account_uuid = a.uuid
    """)
  end

  # V6: the names an account had before Instagram renamed it, so a host still
  # holding an old handle finds the account it already follows.
  defp step(6, :up, prefix) do
    alter table(:phoenix_kit_instagram_accounts, prefix: prefix) do
      add_if_not_exists(:former_usernames, {:array, :string}, null: false, default: [])
    end
  end

  defp step(6, :down, prefix) do
    alter table(:phoenix_kit_instagram_accounts, prefix: prefix) do
      remove_if_exists(:former_usernames, {:array, :string})
    end
  end

  defp step(5, :down, prefix) do
    alter table(:phoenix_kit_instagram_posts, prefix: prefix) do
      remove_if_exists(:incomplete_since, :utc_datetime)
    end

    alter table(:phoenix_kit_instagram_accounts, prefix: prefix) do
      remove_if_exists(:synced_until, :utc_datetime)
      remove_if_exists(:hidden, :boolean)
    end
  end

  # Back to one row per Instagram id: where a post (or frame) is stored for
  # several accounts, all but the earliest copy are deleted, then the counters
  # go back to integer (a value past 2^31 fails the rollback).
  defp step(4, :down, prefix) do
    execute(
      "DROP INDEX IF EXISTS #{Helpers.qualify_table("phoenix_kit_instagram_posts_feed_index", prefix)}"
    )

    for t <- ["phoenix_kit_instagram_media", "phoenix_kit_instagram_posts"] do
      execute("""
      DELETE FROM #{Helpers.qualify_table(t, prefix)} x
      USING #{Helpers.qualify_table(t, prefix)} y
      WHERE x.instagram_id = y.instagram_id AND x.uuid > y.uuid
      """)
    end

    alter table(:phoenix_kit_instagram_accounts, prefix: prefix) do
      modify(:follower_count, :integer)
      modify(:following_count, :integer)
      modify(:posts_count, :integer)
    end

    alter table(:phoenix_kit_instagram_posts, prefix: prefix) do
      modify(:like_count, :integer)
      modify(:comment_count, :integer)
      modify(:view_count, :integer)
    end

    alter table(:phoenix_kit_instagram_account_stats, prefix: prefix) do
      modify(:follower_count, :integer)
      modify(:following_count, :integer)
      modify(:posts_count, :integer)
    end

    for t <- [:phoenix_kit_instagram_posts, :phoenix_kit_instagram_media] do
      drop_if_exists(
        index(t, [:instagram_id], prefix: prefix, name: "#{t}_instagram_id_lookup_index")
      )

      drop_if_exists(
        index(t, [:account_uuid, :instagram_id],
          prefix: prefix,
          name: "#{t}_account_instagram_id_index"
        )
      )

      create_if_not_exists(unique_index(t, [:instagram_id], prefix: prefix))
    end

    alter table(:phoenix_kit_instagram_accounts, prefix: prefix) do
      remove_if_exists(:backfill_cursors, {:array, :text})
    end
  end

  # V2: each account's folder in the Instagram media library.
  defp step(2, :up, prefix) do
    alter table(:phoenix_kit_instagram_accounts, prefix: prefix) do
      add_if_not_exists(:folder_uuid, :uuid)
    end
  end

  defp step(2, :down, prefix) do
    alter table(:phoenix_kit_instagram_accounts, prefix: prefix) do
      remove_if_exists(:folder_uuid, :uuid)
    end
  end

  defp step(1, :down, prefix) do
    drop_if_exists(table(:phoenix_kit_instagram_fetches, prefix: prefix))
    drop_if_exists(table(:phoenix_kit_instagram_media, prefix: prefix))
    drop_if_exists(table(:phoenix_kit_instagram_posts, prefix: prefix))
    drop_if_exists(table(:phoenix_kit_instagram_accounts, prefix: prefix))
  end

  # ── internals ───────────────────────────────────────────────────────────

  defp record_version(_prefix, 0), do: :ok

  defp record_version(prefix, version) do
    execute("COMMENT ON TABLE #{Helpers.qualify_table(@version_table, prefix)} IS '#{version}'")
  end

  defp with_defaults(opts, version) do
    opts = Map.new(opts)
    prefix = opts[:prefix] || @default_prefix

    opts
    |> Map.put(:prefix, prefix)
    |> Map.put_new(:version, version)
    |> Map.put(:escaped_prefix, String.replace(prefix, "'", "''"))
  end

  # 0 when the table is absent; the comment's number when stamped; 1 for an
  # unstamped table that has V1's `failure_count` column.
  defp read_version(repo, escaped_prefix) do
    query = """
    SELECT c.oid IS NOT NULL,
           pg_catalog.obj_description(c.oid, 'pg_class'),
           EXISTS (SELECT 1 FROM information_schema.columns
                   WHERE table_schema = '#{escaped_prefix}'
                     AND table_name = '#{@version_table}'
                     AND column_name = 'failure_count')
    FROM pg_namespace n
    LEFT JOIN pg_class c ON c.relnamespace = n.oid AND c.relname = '#{@version_table}'
    WHERE n.nspname = '#{escaped_prefix}'
    """

    case repo.query(query, [], log: false) do
      {:ok, %{rows: [[true, comment, has_v1?]]}} ->
        case Integer.parse(String.trim(comment || "")) do
          {version, ""} -> version
          _ -> if has_v1?, do: 1, else: 0
        end

      _ ->
        0
    end
  end
end
