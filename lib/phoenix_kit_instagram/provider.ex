defmodule PhoenixKitInstagram.Provider do
  @moduledoc """
  A source of Instagram data. Every provider answers with the same plain maps,
  so the rest of the module never sees a provider's own response format and
  changing provider touches only its adapter.

  A profile:

      %{instagram_id: "123", username: "name", full_name: "Name",
        is_private: false, profile_pic_url: "https://…", profile_pic_id: "…"}

  A post (`kind` is `:photo`, `:video` or `:carousel`; a single photo or video
  has one frame):

      %{instagram_id: "…", shortcode: "C1x…", kind: :carousel,
        taken_at: ~U[…], caption: "…", frames_expected: 3,
        frames: [%{instagram_id: "…", kind: :photo | :video, url: "https://…",
                   poster_url: nil | "https://…", width: 1080, height: 1350,
                   alt_text: "…", caption: nil | "…"}]}

  `conn` is what `PhoenixKitInstagram.Connection.fetch/1` returns: the stored
  integration credentials. Each callback also says how many API calls it made,
  for the daily budget.
  """

  @type conn :: map()
  @type profile :: %{
          instagram_id: String.t(),
          username: String.t(),
          full_name: String.t() | nil,
          is_private: boolean(),
          profile_pic_url: String.t() | nil,
          profile_pic_id: String.t() | nil
        }
  @type frame :: %{
          instagram_id: String.t(),
          kind: :photo | :video,
          url: String.t(),
          poster_url: String.t() | nil,
          width: integer() | nil,
          height: integer() | nil,
          alt_text: String.t() | nil,
          caption: String.t() | nil
        }
  @type post :: %{
          instagram_id: String.t(),
          shortcode: String.t() | nil,
          kind: :photo | :video | :carousel,
          taken_at: DateTime.t() | nil,
          caption: String.t() | nil,
          frames_expected: pos_integer(),
          frames: [frame()]
        }
  @type calls :: non_neg_integer()
  @type error :: {:error, term(), calls()}

  @doc "The profile of `username_or_id` (a username or Instagram's numeric id)."
  @callback fetch_profile(conn(), String.t()) :: {:ok, profile(), calls()} | error()

  @doc """
  One page of an account's posts, newest first. `cursor` is nil for the first
  page; the answer's `next_cursor` is nil when there is no further page.
  """
  @callback fetch_posts(conn(), instagram_id :: String.t(), cursor :: String.t() | nil) ::
              {:ok, %{posts: [post()], next_cursor: String.t() | nil}, calls()} | error()

  @doc "One post by its shortcode or URL, with its author's profile."
  @callback fetch_post(conn(), String.t()) :: {:ok, post(), profile(), calls()} | error()
end
