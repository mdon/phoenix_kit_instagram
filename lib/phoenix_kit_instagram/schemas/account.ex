defmodule PhoenixKitInstagram.Schemas.Account do
  @moduledoc "An Instagram account the module follows."
  use Ecto.Schema
  use PhoenixKit.SchemaPrefix
  import Ecto.Changeset

  @primary_key {:uuid, UUIDv7, autogenerate: true}
  @foreign_key_type UUIDv7

  @statuses ~w(active paused failing gone)

  schema "phoenix_kit_instagram_accounts" do
    field(:username, :string)
    field(:instagram_id, :string)
    field(:full_name, :string)
    field(:is_private, :boolean, default: false)
    field(:status, :string, default: "active")
    field(:owner_ref, :string)
    field(:profile_picture_file_uuid, UUIDv7)
    field(:profile_picture_id, :string)
    field(:next_check_at, :utc_datetime)
    field(:last_checked_at, :utc_datetime)
    field(:last_success_at, :utc_datetime)
    field(:failure_count, :integer, default: 0)
    field(:last_error, :string)
    field(:media_count, :integer, default: 0)
    field(:folder_uuid, UUIDv7)
    field(:biography, :string)
    field(:external_url, :string)
    field(:is_verified, :boolean, default: false)
    field(:category, :string)
    field(:follower_count, :integer)
    field(:following_count, :integer)
    field(:posts_count, :integer)
    field(:kinds, :string)
    field(:interval_hours, :integer)
    field(:store_files, :boolean, default: true)
    field(:paused_by, :string)
    field(:backfill_cursors, {:array, :string}, default: [])
    field(:synced_until, :utc_datetime)
    field(:hidden, :boolean, default: false)
    field(:former_usernames, {:array, :string}, default: [])

    timestamps(type: :utc_datetime)
  end

  def statuses, do: @statuses

  @doc """
  The username in `@name`, `name` or a profile URL (a shared link's
  `?igsh=…` and `#…` are dropped). Instagram usernames: letters, digits, `.`
  and `_`, at most 30 characters.
  """
  def normalize_username(username) when is_binary(username) do
    username
    |> String.trim()
    |> String.replace_prefix("@", "")
    |> String.replace(~r{^(https?://)?([a-z]+\.)?instagram\.com/}i, "")
    |> String.replace(~r{[?#].*$}s, "")
    |> String.trim_trailing("/")
    |> String.downcase()
  end

  def normalize_username(_), do: ""

  @doc "Whether `username` (after `normalize_username/1`) is a valid Instagram username."
  def valid_username?(username),
    do: Regex.match?(~r/^[a-z0-9._]{1,30}$/, normalize_username(username))

  def create_changeset(account, attrs) do
    account
    |> cast(attrs, [:username, :owner_ref, :next_check_at])
    |> update_change(:username, &normalize_username/1)
    |> validate_required([:username])
    |> validate_format(:username, ~r/^[a-z0-9._]{1,30}$/, message: "is not an Instagram username")
    |> unique_constraint(:username, name: :phoenix_kit_instagram_accounts_username_index)
  end

  def update_changeset(account, attrs) do
    account
    |> cast(attrs, [
      :username,
      :former_usernames,
      :instagram_id,
      :full_name,
      :is_private,
      :status,
      :owner_ref,
      :profile_picture_file_uuid,
      :profile_picture_id,
      :next_check_at,
      :last_checked_at,
      :last_success_at,
      :failure_count,
      :last_error,
      :media_count,
      :folder_uuid,
      :biography,
      :external_url,
      :is_verified,
      :category,
      :follower_count,
      :following_count,
      :posts_count,
      :kinds,
      :interval_hours,
      :store_files,
      :paused_by,
      :backfill_cursors,
      :synced_until,
      :hidden
    ])
    |> update_change(:username, &normalize_username/1)
    |> validate_inclusion(:status, @statuses)
    |> unique_constraint(:username, name: :phoenix_kit_instagram_accounts_username_index)
  end
end
