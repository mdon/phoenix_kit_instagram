defmodule PhoenixKitInstagram.Schemas.Fetch do
  @moduledoc "One visit to an account, or one post fetched by URL: the crawler's log."
  use Ecto.Schema
  use PhoenixKit.SchemaPrefix

  @primary_key {:uuid, UUIDv7, autogenerate: true}
  @foreign_key_type UUIDv7

  schema "phoenix_kit_instagram_fetches" do
    belongs_to(:account, PhoenixKitInstagram.Schemas.Account,
      foreign_key: :account_uuid,
      references: :uuid
    )

    field(:kind, :string)
    field(:username, :string)
    field(:started_at, :utc_datetime_usec)
    field(:finished_at, :utc_datetime_usec)
    field(:result, :string)
    field(:new_posts, :integer, default: 0)
    field(:new_media, :integer, default: 0)
    field(:api_calls, :integer, default: 0)
    field(:error, :string)
    field(:inserted_at, :utc_datetime, read_after_writes: true)
  end
end
