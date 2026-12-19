defmodule PhoenixKitInstagram.Schemas.AccountStat do
  @moduledoc "An account's follower, following and post counts on one day (one row a day)."
  use Ecto.Schema
  use PhoenixKit.SchemaPrefix

  @primary_key false
  @foreign_key_type UUIDv7

  schema "phoenix_kit_instagram_account_stats" do
    field(:account_uuid, UUIDv7)
    field(:on, :date)
    field(:follower_count, :integer)
    field(:following_count, :integer)
    field(:posts_count, :integer)
  end
end
