defmodule PhoenixKitInstagram.Schemas.Media do
  @moduledoc """
  One stored picture or video: a single post's file, or one carousel frame.
  `file_uuid` (and `poster_file_uuid` for a video) are PhoenixKit storage files.
  """
  use Ecto.Schema
  use PhoenixKit.SchemaPrefix
  import Ecto.Changeset

  @primary_key {:uuid, UUIDv7, autogenerate: true}
  @foreign_key_type UUIDv7

  schema "phoenix_kit_instagram_media" do
    belongs_to(:post, PhoenixKitInstagram.Schemas.Post,
      foreign_key: :post_uuid,
      references: :uuid
    )

    belongs_to(:account, PhoenixKitInstagram.Schemas.Account,
      foreign_key: :account_uuid,
      references: :uuid
    )

    field(:instagram_id, :string)
    field(:position, :integer, default: 1)
    field(:kind, :string)
    field(:taken_at, :utc_datetime)
    field(:alt_text, :string)
    field(:caption, :string)
    field(:width, :integer)
    field(:height, :integer)
    field(:duration_ms, :integer)
    field(:file_uuid, UUIDv7)
    field(:poster_file_uuid, UUIDv7)

    timestamps(type: :utc_datetime)
  end

  def changeset(media, attrs) do
    media
    |> cast(attrs, [
      :post_uuid,
      :account_uuid,
      :instagram_id,
      :position,
      :kind,
      :taken_at,
      :alt_text,
      :caption,
      :width,
      :height,
      :duration_ms,
      :file_uuid,
      :poster_file_uuid
    ])
    |> validate_required([:post_uuid, :account_uuid, :instagram_id, :kind])
    |> validate_inclusion(:kind, ~w(photo video))
    |> unique_constraint([:account_uuid, :instagram_id],
      name: :phoenix_kit_instagram_media_account_instagram_id_index
    )
  end
end
