defmodule PhoenixKitInstagram.Importer do
  @moduledoc """
  Stores provider posts: downloads each frame into the Instagram library and
  writes the post and media rows. Everything is deduplicated by Instagram's
  ids, so importing the same post twice stores nothing new; a carousel whose
  frames were not all stored last time gets the missing ones.

  One bad frame is skipped and the rest kept, as production does.
  """

  import Ecto.Query
  require Logger

  alias PhoenixKitInstagram.{Config, MediaStore}
  alias PhoenixKitInstagram.Schemas.{Account, Media, Post}

  defp repo, do: PhoenixKit.RepoHelper.repo()

  @doc "Whether a post with this Instagram id is already stored (and complete)."
  def known?(%{instagram_id: id, frames_expected: expected}) do
    stored =
      repo().one(
        from(p in Post,
          where: p.instagram_id == ^id,
          left_join: m in Media,
          on: m.post_uuid == p.uuid,
          group_by: p.uuid,
          select: count(m.uuid)
        )
      )

    is_integer(stored) and stored >= expected
  end

  @doc """
  Imports `posts` for `account`. Answers `{new_posts, [new media uuids], [errors]}`.
  Posts of a kind switched off in the settings are left out.
  """
  def import_posts(%Account{} = account, posts) do
    kinds = Config.fetch_kinds()

    posts
    |> Enum.filter(&(Atom.to_string(&1.kind) in kinds))
    |> Enum.sort_by(&(&1.taken_at && DateTime.to_unix(&1.taken_at)))
    |> Enum.reduce({0, [], []}, fn post, {n, media, errors} ->
      case import_post(account, post) do
        {:ok, :new, uuids} -> {n + 1, media ++ uuids, errors}
        {:ok, :existing, uuids} -> {n, media ++ uuids, errors}
        {:error, reason} -> {n, media, [{post.shortcode, reason} | errors]}
      end
    end)
  end

  @doc "Imports one post. `{:ok, :new | :existing, new_media_uuids}` or `{:error, reason}`."
  def import_post(%Account{} = account, post) do
    {status, post_row} =
      case repo().get_by(Post, instagram_id: post.instagram_id) do
        nil -> {:new, nil}
        row -> {:existing, row}
      end

    stored_ids =
      if post_row,
        do:
          repo().all(
            from(m in Media, where: m.post_uuid == ^post_row.uuid, select: m.instagram_id)
          ),
        else: []

    frames =
      post.frames
      |> Enum.with_index(1)
      |> Enum.reject(fn {f, _} -> f.instagram_id in stored_ids end)

    stored =
      Enum.flat_map(frames, fn {frame, position} ->
        case store_frame(account, post, frame, position) do
          {:ok, attrs} ->
            [attrs]

          {:error, reason} ->
            Logger.warning(
              "[instagram] frame #{position} of #{post.shortcode} not stored: #{inspect(reason)}"
            )

            []
        end
      end)

    if post_row == nil and stored == [] and frames != [] do
      {:error, :no_frame_stored}
    else
      row = post_row || insert_post!(account, post)

      # One insert per frame, outside a transaction: a frame another job
      # stored meanwhile fails its unique index and is simply left out.
      uuids =
        Enum.flat_map(stored, fn attrs ->
          %Media{}
          |> Media.changeset(Map.merge(attrs, %{post_uuid: row.uuid, account_uuid: account.uuid}))
          |> repo().insert()
          |> case do
            {:ok, media} -> [media.uuid]
            {:error, _changeset} -> []
          end
        end)

      {:ok, status, uuids}
    end
  end

  defp insert_post!(account, post) do
    %Post{}
    |> Post.changeset(%{
      account_uuid: account.uuid,
      instagram_id: post.instagram_id,
      shortcode: post.shortcode,
      kind: Atom.to_string(post.kind),
      taken_at: post.taken_at,
      caption: post.caption,
      frames_expected: post.frames_expected
    })
    |> repo().insert!(
      on_conflict: {:replace, [:updated_at]},
      conflict_target: :instagram_id,
      returning: true
    )
  end

  defp store_frame(account, post, frame, position) do
    base = "#{account.username}-#{post.shortcode || post.instagram_id}-#{position}"

    with {:ok, file_uuid} <- MediaStore.store(frame.url, frame.kind, base),
         {:ok, poster_uuid} <- store_poster(frame, base) do
      title = title(account, post, position)
      text = frame.caption || post.caption

      MediaStore.place(file_uuid, account, %{
        "title" => title,
        "alt" => frame.alt_text,
        "description" => text
      })

      MediaStore.place(poster_uuid, account, %{
        "title" => title <> " (cover)",
        "alt" => frame.alt_text
      })

      {:ok,
       %{
         instagram_id: frame.instagram_id,
         position: position,
         kind: Atom.to_string(frame.kind),
         taken_at: post.taken_at,
         alt_text: frame.alt_text,
         caption: frame.caption,
         width: frame.width,
         height: frame.height,
         file_uuid: file_uuid,
         poster_file_uuid: poster_uuid
       }}
    end
  end

  defp store_poster(%{kind: :video, poster_url: url}, base) when is_binary(url) and url != "" do
    case MediaStore.store(url, :photo, base <> "-poster") do
      {:ok, uuid} -> {:ok, uuid}
      # A video without its poster is still worth keeping.
      {:error, _} -> {:ok, nil}
    end
  end

  defp store_poster(_frame, _base), do: {:ok, nil}

  @doc """
  Files an account's already stored media into its folder with titles and
  text (media stored before module V2, or after a file was moved by hand).
  Text staff have written is kept. Answers the number of files looked at.
  """
  def refile(%Account{} = account) do
    rows =
      repo().all(
        from(m in Media,
          join: p in assoc(m, :post),
          where: m.account_uuid == ^account.uuid,
          select: {m, p}
        )
      )

    for {media, post} <- rows do
      title =
        title(
          account,
          %{taken_at: post.taken_at, frames: List.duplicate(nil, post.frames_expected || 1)},
          media.position
        )

      MediaStore.place(media.file_uuid, account, %{
        "title" => title,
        "alt" => media.alt_text,
        "description" => media.caption || post.caption
      })

      MediaStore.place(media.poster_file_uuid, account, %{
        "title" => title <> " (cover)",
        "alt" => media.alt_text
      })
    end

    MediaStore.place(account.profile_picture_file_uuid, account, %{
      "title" => "@#{account.username} · profile picture",
      "alt" => "Profile picture of @#{account.username}"
    })

    length(rows)
  end

  # "@someone · 2026-12-10 · 2/3"
  defp title(account, post, position) do
    date = post.taken_at && post.taken_at |> DateTime.to_date() |> Date.to_iso8601()
    frames = length(post.frames)

    ["@" <> account.username, date, if(frames > 1, do: "#{position}/#{frames}")]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" · ")
  end
end
