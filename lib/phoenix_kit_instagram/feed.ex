defmodule PhoenixKitInstagram.Feed do
  @moduledoc """
  Reading stored Instagram media from the host application: an artist's
  latest posts on a profile page, a wall of everything tagged `#something`,
  the newest reels across a group of accounts.

      Feed.latest(owner_ref: "artist:0193…", limit: 12)
      Feed.latest(username: "some.photographer", kinds: [:photo])
      Feed.latest(owner_prefix: "company:", since: ~U[2026-12-01 00:00:00Z])
      Feed.latest(hashtag: "fashionweek", limit: 30)

  Each entry is a plain map with the frame's URLs (signed, ready for an
  `<img>` or `<video>`), its size, the post's caption, link, date and
  engagement numbers. Frames whose file was not stored (an account set to
  keep no files) are left out unless `with_files: false`.

  By default only accounts that are shown are read: not one the host app
  paused (an unpublished profile, an old handle) and not one gone from
  Instagram. `include_hidden: true` reads them too. An unknown option raises,
  so a misspelt filter never widens a public page to every account.

  `PhoenixKitInstagram.Web.Components.feed/1` renders a grid of these.
  """

  import Ecto.Query

  alias PhoenixKitInstagram.MediaStore
  alias PhoenixKitInstagram.Schemas.{Account, Media, Post}

  defp repo, do: PhoenixKit.RepoHelper.repo()

  @type entry :: %{
          uuid: String.t(),
          kind: :photo | :video,
          url: String.t() | nil,
          thumb_url: String.t() | nil,
          poster_url: String.t() | nil,
          file_uuid: String.t() | nil,
          width: integer() | nil,
          height: integer() | nil,
          alt: String.t() | nil,
          caption: String.t() | nil,
          taken_at: DateTime.t() | nil,
          position: integer(),
          post_kind: String.t(),
          shortcode: String.t() | nil,
          permalink: String.t() | nil,
          like_count: integer() | nil,
          comment_count: integer() | nil,
          view_count: integer() | nil,
          username: String.t(),
          owner_ref: String.t() | nil,
          post_uuid: String.t(),
          account_uuid: String.t(),
          frames: integer()
        }

  @options [
    :owner_ref,
    :owner_prefix,
    :username,
    :account_uuid,
    :kinds,
    :post_kinds,
    :first_frame_only,
    :hashtag,
    :mention,
    :since,
    :until,
    :limit,
    :offset,
    :with_files,
    :variant,
    :include_hidden
  ]

  @doc """
  The newest frames, newest post first. Options (all optional):

    * `owner_ref:` — one owner, or a list of them
    * `owner_prefix:` — every owner whose ref starts with this (`"artist:"`)
    * `username:` — one account, or a list
    * `account_uuid:` — one account
    * `kinds:` — `[:photo, :video]` (frames), default both
    * `post_kinds:` — `[:photo, :video, :carousel]`, default all
    * `first_frame_only:` — one entry per post (its cover), default false
    * `hashtag:` / `mention:` — posts whose caption has it (without # or @)
    * `since:` / `until:` — `DateTime` bounds on the post date
    * `limit:` (default 24, at most 500) and `offset:`
    * `with_files:` — default true; false also returns frames with no file
    * `variant:` — the size for `thumb_url`, default `"medium"`
    * `include_hidden:` — default false; true also reads accounts paused by
      the host app and accounts gone from Instagram

  The order is stable (post date, then post, then frame), so `offset`
  pages don't repeat or skip entries while nothing new arrives.
  """
  @spec latest(keyword()) :: [entry()]
  def latest(opts \\ []) do
    opts = Keyword.validate!(opts, @options)
    limit = opts |> Keyword.get(:limit, 24) |> to_int(24) |> min(500) |> max(1)
    offset = opts |> Keyword.get(:offset, 0) |> to_int(0) |> max(0)
    variant = Keyword.get(opts, :variant, "medium")

    from(m in Media,
      join: p in Post,
      on: p.uuid == m.post_uuid,
      join: a in Account,
      on: a.uuid == m.account_uuid,
      order_by: [
        desc_nulls_last: p.taken_at,
        desc: p.inserted_at,
        desc: p.uuid,
        asc: m.position,
        asc: m.uuid
      ],
      limit: ^limit,
      offset: ^offset,
      select:
        {m,
         %{
           uuid: p.uuid,
           kind: p.kind,
           shortcode: p.shortcode,
           caption: p.caption,
           taken_at: p.taken_at,
           like_count: p.like_count,
           comment_count: p.comment_count,
           view_count: p.view_count,
           frames_expected: p.frames_expected
         }, %{uuid: a.uuid, username: a.username, owner_ref: a.owner_ref}}
    )
    |> where_opts(opts)
    |> repo().all()
    |> Enum.map(&entry(&1, variant))
  end

  @doc "How many frames `latest/1` would find with these options (ignoring limit)."
  def count(opts \\ []) do
    opts = Keyword.validate!(opts, @options)

    from(m in Media,
      join: p in Post,
      on: p.uuid == m.post_uuid,
      join: a in Account,
      on: a.uuid == m.account_uuid
    )
    |> where_opts(opts)
    |> repo().aggregate(:count)
  end

  defp where_opts(query, opts) do
    Enum.reduce(opts, query, fn
      {:owner_ref, refs}, q when is_list(refs) ->
        where(q, [_m, _p, a], a.owner_ref in ^refs)

      {:owner_ref, nil}, q ->
        where(q, [_m, _p, a], is_nil(a.owner_ref))

      {:owner_ref, ref}, q ->
        where(q, [_m, _p, a], a.owner_ref == ^ref)

      {:owner_prefix, prefix}, q ->
        where(q, [_m, _p, a], like(a.owner_ref, ^(escape(prefix) <> "%")))

      {:username, names}, q when is_list(names) ->
        names = Enum.map(names, &Account.normalize_username/1)
        where(q, [_m, _p, a], fragment("lower(?)", a.username) in ^names)

      {:username, name}, q ->
        where(
          q,
          [_m, _p, a],
          fragment("lower(?)", a.username) == ^Account.normalize_username(name)
        )

      {:account_uuid, uuid}, q ->
        where(q, [m], m.account_uuid == ^uuid)

      {:kinds, kinds}, q ->
        where(q, [m], m.kind in ^Enum.map(kinds, &to_string/1))

      {:post_kinds, kinds}, q ->
        where(q, [_m, p], p.kind in ^Enum.map(kinds, &to_string/1))

      {:first_frame_only, true}, q ->
        where(q, [m], m.position == 1)

      # `@>` (contains) is what the GIN indexes on these arrays serve.
      {:hashtag, tag}, q ->
        tag = tag |> String.trim_leading("#") |> String.downcase()
        where(q, [_m, p], fragment("? @> ?::varchar[]", p.hashtags, ^[tag]))

      {:mention, name}, q ->
        name = name |> String.trim_leading("@") |> String.downcase()
        where(q, [_m, p], fragment("? @> ?::varchar[]", p.mentions, ^[name]))

      {:since, dt}, q ->
        where(q, [_m, p], p.taken_at >= ^dt)

      {:until, dt}, q ->
        where(q, [_m, p], p.taken_at < ^dt)

      {:with_files, false}, q ->
        q

      _other, q ->
        q
    end)
    |> then(fn q ->
      if Keyword.get(opts, :with_files, true),
        do: where(q, [m], not is_nil(m.file_uuid)),
        else: q
    end)
    |> then(fn q ->
      # Only a real `true` shows hidden accounts ("false" from a form
      # doesn't). Hidden: gone, made private since, or hidden by the host
      # (its owner unpublished).
      if Keyword.get(opts, :include_hidden, false) == true,
        do: q,
        else:
          where(
            q,
            [_m, _p, a],
            a.status != "gone" and not a.hidden and not a.is_private
          )
    end)
  end

  defp to_int(n, _default) when is_integer(n), do: n

  defp to_int(v, default) do
    case Integer.parse(to_string(v)) do
      {n, _} -> n
      :error -> default
    end
  end

  defp escape(s), do: String.replace(s, ~w(% _ \\), &("\\" <> &1))

  defp entry({m, p, a}, variant) do
    kind = String.to_existing_atom(m.kind)

    %{
      uuid: m.uuid,
      kind: kind,
      url: MediaStore.url(m.file_uuid, "original"),
      thumb_url:
        if(kind == :video,
          do: MediaStore.url(m.poster_file_uuid, variant),
          else: MediaStore.url(m.file_uuid, variant)
        ),
      poster_url: MediaStore.url(m.poster_file_uuid, "original"),
      file_uuid: m.file_uuid,
      width: m.width,
      height: m.height,
      alt: m.alt_text,
      caption: m.caption || p.caption,
      taken_at: p.taken_at,
      position: m.position,
      post_kind: p.kind,
      shortcode: p.shortcode,
      permalink: permalink(p),
      like_count: p.like_count,
      comment_count: p.comment_count,
      view_count: p.view_count,
      username: a.username,
      owner_ref: a.owner_ref,
      post_uuid: p.uuid,
      account_uuid: a.uuid,
      frames: p.frames_expected
    }
  end

  @doc "The post's address on Instagram."
  def permalink(%{shortcode: code, kind: "video"}) when is_binary(code),
    do: "https://www.instagram.com/reel/#{code}/"

  def permalink(%{shortcode: code}) when is_binary(code),
    do: "https://www.instagram.com/p/#{code}/"

  def permalink(_), do: nil
end
