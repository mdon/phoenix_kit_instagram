defmodule PhoenixKitInstagram.Importer do
  @moduledoc """
  Stores provider posts: downloads each frame into the Instagram library and
  writes the post and media rows.

  Posts and frames are unique per account by Instagram's ids: importing the
  same post twice stores nothing new, and a post two followed accounts share
  (a collab) is stored for each, its file only once. A carousel whose frames
  were not all stored last time gets the missing ones, and a frame stored
  without its file (the account kept no files then) gets it once the account
  keeps files again.

  One bad frame is skipped and the rest kept, as production does; the visit
  reports it.
  """

  import Ecto.Query
  require Logger

  alias PhoenixKitInstagram.{Accounts, MediaStore}
  alias PhoenixKitInstagram.Schemas.{Account, Media, Post}

  defp repo, do: PhoenixKit.RepoHelper.repo()

  @retry_days 7

  @doc """
  The Instagram ids of `posts` this account already has complete: every
  frame the provider sent is stored (with its file, if the account keeps
  files), compared frame by frame. A post left incomplete for a week (a
  frame too big, gone from the CDN) counts as complete, so it is not tried
  on every visit for ever. One query.
  """
  def known_ids(%Account{} = account, posts) do
    ids = posts |> Enum.map(& &1.instagram_id) |> Enum.uniq()
    with_files? = account.store_files != false

    rows =
      if ids == [] do
        []
      else
        from(p in Post,
          where: p.account_uuid == ^account.uuid and p.instagram_id in ^ids,
          left_join: m in Media,
          on: m.post_uuid == p.uuid and (not (^with_files?) or not is_nil(m.file_uuid)),
          select: {p.instagram_id, p.incomplete_since, m.instagram_id}
        )
        |> repo().all()
      end

    stored =
      Enum.reduce(rows, %{}, fn {post_id, since, frame_id}, acc ->
        Map.update(acc, post_id, {since, MapSet.new(List.wrap(frame_id))}, fn {s, set} ->
          {s, if(frame_id, do: MapSet.put(set, frame_id), else: set)}
        end)
      end)

    give_up = DateTime.add(DateTime.utc_now(), -@retry_days * 86_400)

    for post <- posts,
        {since, frames} = stored[post.instagram_id] || {nil, nil},
        frames != nil,
        complete?(post, frames) or (since != nil and DateTime.compare(since, give_up) == :lt),
        into: MapSet.new(),
        do: post.instagram_id
  end

  # Every frame sent (with an id) is stored. A provider that sends no frames
  # for a known post: by count.
  defp complete?(%{frames: [_ | _] = frames}, stored) do
    frames
    |> Enum.map(& &1.instagram_id)
    |> Enum.filter(&(is_binary(&1) and &1 != ""))
    |> Enum.all?(&MapSet.member?(stored, &1))
  end

  defp complete?(post, stored), do: MapSet.size(stored) >= (post[:frames_expected] || 1)

  @doc false
  def newest_taken_at(posts) when is_list(posts) do
    posts
    |> Enum.map(& &1.taken_at)
    |> Enum.reject(&is_nil/1)
    |> Enum.max(DateTime, fn -> nil end)
  end

  @doc """
  Imports `posts` for `account`. Answers `{new_posts, [new media uuids], [errors]}`;
  an error is `{shortcode, reason}`, and a post kept with some frames missing
  gives `{shortcode, {:frames_missing, n}}`. Posts of a kind switched off
  (for this account, or in the settings) are left out.
  """
  def import_posts(%Account{} = account, posts) do
    kinds = Accounts.kinds_for(account)

    posts
    |> Enum.filter(&(Atom.to_string(&1.kind) in kinds))
    |> Enum.sort_by(&(&1.taken_at && DateTime.to_unix(&1.taken_at)))
    |> Enum.reduce({0, [], []}, fn post, {n, media, errors} ->
      {result, missing} = import_post_counted(account, post)

      errors =
        if missing > 0, do: [{post.shortcode, {:frames_missing, missing}} | errors], else: errors

      case result do
        {:ok, :new, uuids} -> {n + 1, media ++ uuids, errors}
        {:ok, :existing, uuids} -> {n, media ++ uuids, errors}
        {:error, reason} -> {n, media, [{post.shortcode, reason} | errors]}
      end
    end)
    |> then(fn {n, media, errors} -> {n, media, Enum.reverse(errors)} end)
  end

  @doc "Imports one post. `{:ok, :new | :existing, new_media_uuids}` or `{:error, reason}`."
  def import_post(%Account{} = account, post) do
    {result, _missing} = import_post_counted(account, post)
    result
  end

  defp import_post_counted(account, post) do
    {status, post_row} =
      case repo().get_by(Post, account_uuid: account.uuid, instagram_id: post.instagram_id) do
        nil -> {:new, nil}
        row -> {:existing, row}
      end

    stored =
      if post_row,
        do:
          repo().all(from(m in Media, where: m.post_uuid == ^post_row.uuid))
          |> Map.new(&{&1.instagram_id, &1}),
        else: %{}

    keep_files? = account.store_files != false

    # New frames, and frames stored earlier without their file. A frame with
    # no id or no address can't be stored or recognised later: left out.
    todo =
      post.frames
      |> Enum.with_index(1)
      |> Enum.filter(fn {f, _} -> is_binary(f.instagram_id) and f.instagram_id != "" end)
      |> Enum.filter(fn {f, _} ->
        case stored[f.instagram_id] do
          nil -> true
          %Media{file_uuid: nil} -> keep_files?
          _ -> false
        end
      end)

    results =
      Enum.map(todo, fn {frame, position} ->
        {frame, store_frame(account, post, frame, position)}
      end)

    ok = for {frame, {:ok, attrs}} <- results, do: {frame, attrs}

    missing =
      Enum.count(results, fn
        {frame, {:error, reason}} ->
          Logger.warning(
            "[instagram] frame #{frame.instagram_id} of #{post.shortcode} not stored: #{inspect(reason)}"
          )

          true

        _ ->
          false
      end)

    # A new post whose frames all failed is still written (marked
    # incomplete), so the week's limit has a start; the visit reports it.
    case post_row || insert_post(account, post) do
      {:error, reason} ->
        # The account was removed meanwhile: the files just stored go back.
        MediaStore.delete(
          Enum.flat_map(ok, fn {_, a} -> [a[:file_uuid], a[:poster_file_uuid]] end)
        )

        {{:error, reason}, 0}

      row ->
        uuids =
          Enum.flat_map(ok, fn {frame, attrs} ->
            case stored[frame.instagram_id] do
              nil -> insert_media(account, row, attrs, post)
              media -> fill_file(media, attrs)
            end
          end)

        mark_completeness(row, missing > 0)

        if post_row == nil and ok == [] and todo != [],
          do: {{:error, :no_frame_stored}, 0},
          else: {{:ok, status, uuids}, missing}
    end
  end

  defp mark_completeness(%Post{incomplete_since: nil} = row, true) do
    now = DateTime.utc_now() |> DateTime.truncate(:second)
    repo().update_all(from(p in Post, where: p.uuid == ^row.uuid), set: [incomplete_since: now])
  end

  defp mark_completeness(%Post{incomplete_since: since} = row, false) when since != nil,
    do:
      repo().update_all(from(p in Post, where: p.uuid == ^row.uuid), set: [incomplete_since: nil])

  defp mark_completeness(_row, _missing?), do: :ok

  defp insert_media(account, row, attrs, post) do
    %Media{}
    |> Media.changeset(Map.merge(attrs, %{post_uuid: row.uuid, account_uuid: account.uuid}))
    |> repo().insert(on_conflict: :nothing, conflict_target: [:account_uuid, :instagram_id])
    |> case do
      {:ok, media} ->
        # With "on conflict do nothing" the struct carries a uuid made here
        # even when another job stored the frame meanwhile: only a row that
        # exists is new.
        if repo().exists?(from(m in Media, where: m.uuid == ^media.uuid)) do
          [media.uuid]
        else
          MediaStore.delete([attrs[:file_uuid], attrs[:poster_file_uuid]])
          []
        end

      {:error, changeset} ->
        Logger.warning(
          "[instagram] frame of #{post.shortcode} not saved: #{inspect(changeset.errors)}"
        )

        # The file just stored has no row: let it go (it stays if another
        # account uses the same bytes).
        MediaStore.delete([attrs[:file_uuid], attrs[:poster_file_uuid]])
        []
    end
  end

  defp fill_file(media, attrs) do
    media
    |> Media.changeset(Map.take(attrs, [:file_uuid, :poster_file_uuid]))
    |> repo().update()
    |> case do
      {:ok, m} -> [m.uuid]
      {:error, _} -> []
    end
  end

  @doc """
  Refreshes what may have changed on posts already stored, from the pages a
  visit reads anyway: likes, comments, views, the caption (with its mentions
  and hashtags), the location, tagged people and coauthors. Only what the
  provider sent is written: a value it left out keeps the stored one.
  Answers how many posts were updated.
  """
  def update_metrics(%Account{} = account, posts) do
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    Enum.count(posts, fn post ->
      changes =
        post
        |> metrics()
        |> Map.merge(%{
          location_name: Map.get(post, :location_name),
          location_lat: Map.get(post, :location_lat),
          location_lng: Map.get(post, :location_lng),
          # nil: not sent (kept); []: removed on Instagram.
          tagged: Map.get(post, :tagged),
          coauthors: Map.get(post, :coauthors)
        })
        |> Map.merge(caption_changes(Map.get(post, :caption)))
        |> Map.reject(fn {_, v} -> is_nil(v) end)

      if changes == %{} do
        false
      else
        {n, _} =
          repo().update_all(
            from(p in Post,
              where: p.account_uuid == ^account.uuid and p.instagram_id == ^post.instagram_id
            ),
            set: Enum.to_list(Map.put(changes, :metrics_at, now))
          )

        n > 0
      end
    end)
  end

  defp caption_changes(caption) when is_binary(caption),
    do: %{caption: caption, mentions: mentions(caption), hashtags: hashtags(caption)}

  defp caption_changes(_), do: %{}

  defp metrics(post) do
    %{
      like_count: Map.get(post, :like_count),
      comment_count: Map.get(post, :comment_count),
      view_count: Map.get(post, :view_count)
    }
  end

  @mention ~r/(?<![\w.])@([A-Za-z0-9._]{1,30})/u
  @hashtag ~r/(?<![\w&])#([\p{L}\p{N}_]{1,100})/u

  @doc "The @usernames in a caption, lower case, in order, without repeats."
  def mentions(nil), do: []

  def mentions(text) do
    @mention
    |> Regex.scan(text, capture: :all_but_first)
    |> Enum.map(fn [m] -> m |> String.trim_trailing(".") |> String.downcase() end)
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
  end

  @doc "The #hashtags in a caption, lower case, in order, without repeats."
  def hashtags(nil), do: []

  def hashtags(text) do
    @hashtag
    |> Regex.scan(text, capture: :all_but_first)
    |> Enum.map(fn [h] -> String.downcase(h) end)
    |> Enum.uniq()
  end

  defp insert_post(account, post) do
    insert_post!(account, post)
  rescue
    # The account row is gone (removed while this ran).
    e in [Ecto.ConstraintError, Postgrex.Error] ->
      Logger.info(
        "[instagram] post #{post.shortcode} not saved: #{Exception.message(e) |> String.slice(0, 200)}"
      )

      {:error, :account_gone}
  end

  defp insert_post!(account, post) do
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    %Post{}
    |> Post.changeset(
      Map.merge(metrics(post), %{
        account_uuid: account.uuid,
        instagram_id: post.instagram_id,
        shortcode: post.shortcode,
        kind: Atom.to_string(post.kind),
        taken_at: post.taken_at,
        caption: post.caption,
        frames_expected: post.frames_expected,
        location_name: Map.get(post, :location_name),
        location_lat: Map.get(post, :location_lat),
        location_lng: Map.get(post, :location_lng),
        mentions: mentions(post.caption),
        hashtags: hashtags(post.caption),
        tagged: Map.get(post, :tagged) || [],
        coauthors: Map.get(post, :coauthors) || [],
        raw: Map.get(post, :raw),
        metrics_at: now
      })
    )
    |> repo().insert!(
      on_conflict: {:replace, [:updated_at]},
      conflict_target: [:account_uuid, :instagram_id],
      returning: true
    )
  end

  # An account set to keep no files: the frame's details only.
  defp store_frame(%Account{store_files: false}, post, frame, position) do
    {:ok,
     %{
       instagram_id: frame.instagram_id,
       position: position,
       kind: Atom.to_string(frame.kind),
       taken_at: post.taken_at,
       alt_text: frame.alt_text,
       caption: frame.caption,
       width: frame.width,
       duration_ms: Map.get(frame, :duration_ms),
       height: frame.height,
       file_uuid: nil,
       poster_file_uuid: nil
     }}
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
         duration_ms: Map.get(frame, :duration_ms),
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
          # Not the whole post (its raw answer can be large).
          select:
            {m, %{taken_at: p.taken_at, frames_expected: p.frames_expected, caption: p.caption}}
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
