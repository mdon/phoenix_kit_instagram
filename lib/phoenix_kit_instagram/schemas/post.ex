defmodule PhoenixKitInstagram.Schemas.Post do
  @moduledoc "One Instagram post: a photo, a video or a carousel."
  use Ecto.Schema
  use PhoenixKit.SchemaPrefix
  import Ecto.Changeset

  @primary_key {:uuid, UUIDv7, autogenerate: true}
  @foreign_key_type UUIDv7

  schema "phoenix_kit_instagram_posts" do
    belongs_to(:account, PhoenixKitInstagram.Schemas.Account,
      foreign_key: :account_uuid,
      references: :uuid
    )

    field(:instagram_id, :string)
    field(:shortcode, :string)
    field(:kind, :string)
    field(:taken_at, :utc_datetime)
    field(:caption, :string)
    field(:frames_expected, :integer, default: 1)
    field(:like_count, :integer)
    field(:comment_count, :integer)
    field(:view_count, :integer)
    field(:location_name, :string)
    field(:location_lat, :float)
    field(:location_lng, :float)
    field(:mentions, {:array, :string}, default: [])
    field(:hashtags, {:array, :string}, default: [])
    field(:tagged, {:array, :string}, default: [])
    field(:coauthors, {:array, :string}, default: [])
    field(:raw, :map)
    field(:metrics_at, :utc_datetime)
    field(:incomplete_since, :utc_datetime)

    has_many(:media, PhoenixKitInstagram.Schemas.Media,
      foreign_key: :post_uuid,
      references: :uuid
    )

    timestamps(type: :utc_datetime)
  end

  def changeset(post, attrs) do
    post
    |> cast(attrs, [
      :account_uuid,
      :instagram_id,
      :shortcode,
      :kind,
      :taken_at,
      :caption,
      :frames_expected,
      :like_count,
      :comment_count,
      :view_count,
      :location_name,
      :location_lat,
      :location_lng,
      :mentions,
      :hashtags,
      :tagged,
      :coauthors,
      :raw,
      :metrics_at,
      :incomplete_since
    ])
    |> validate_required([:account_uuid, :instagram_id, :kind])
    |> validate_inclusion(:kind, ~w(photo video carousel))
    |> unique_constraint([:account_uuid, :instagram_id],
      name: :phoenix_kit_instagram_posts_account_instagram_id_index
    )
  end
end
