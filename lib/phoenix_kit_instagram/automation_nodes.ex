defmodule PhoenixKitInstagram.AutomationNodes do
  @moduledoc """
  Instagram's nodes for PhoenixKit Automation (plain data; this module does
  not depend on Automation, which finds `PhoenixKitInstagram.automation_nodes/0`).

    * **New Instagram media** (trigger): one run per photo or video copied in,
      newest last, optionally only some accounts or kinds. It polls the media
      table (a cursor on the time-ordered uuid) and is woken by this module's
      `{:instagram_new_media, …}` broadcasts, so a missed message is caught
      by the next minute's poll.
    * **New Instagram post** (trigger): one run per post, with its media as a
      list (for "For each" over a carousel).
    * **Get Instagram post**: the post, its account and all its media for an
      item that names a `media_uuid` or `post_uuid`.

  The item a media run starts with: `media_uuid`, `file_uuid` (the copied
  file in Storage), `poster_file_uuid` (a video's still), `kind` (`photo` /
  `video`), `position`, `caption` (the post's, or the frame's own),
  `alt_text`, `width`, `height`, `duration_ms`, `taken_at`, `post_uuid`,
  `shortcode`, `post_url`, `account_uuid`, `username`, `owner_ref`.
  """

  import Ecto.Query

  alias PhoenixKitInstagram.Schemas.{Account, Media, Post}

  @accounts %{
    key: "accounts",
    label: "Accounts",
    type: :list,
    default: [],
    help: "Usernames to take, without @. Empty: every account the Instagram module follows (add accounts in Instagram → Accounts)."
  }

  @start %{
    key: "start",
    label: "On switching on",
    type: :select,
    default: "new",
    options: [{"Only media that arrives from now on", "new"}, {"Also everything already copied", "all"}]
  }

  def nodes do
    [
      %{
        key: "instagram.new_media",
        name: "New Instagram media",
        description: "Starts a run for each photo or video copied in from a followed Instagram account.",
        details: "Where the data comes from: the Instagram module (Instagram in the sidebar), not this node. You add the accounts to follow there (Instagram \u2192 Accounts). Its crawler wakes every 5 minutes and visits the accounts that are due, 10 per round by default, each account about once every 24 hours; both are set in Instagram \u2192 Settings, with a daily limit of API calls. For the crawler, new means posts newer than the ones it already copied from that account. It copies their photos and videos into the Media library (the Instagram library, a folder per account).\n\nThis node never calls Instagram itself: it watches what the crawler copied and starts one run per photo or video. New here means copied after the workflow was switched on, or also everything copied before, if you chose that when switching on. Accounts narrows it to some usernames; empty means every account the module follows. When it runs (as things arrive, or in a nightly batch) is set when you switch the workflow on.\n\nThe run starts with: file_uuid (the copied file), poster_file_uuid (a video's still), kind (photo or video), width, height, duration_ms, caption, alt_text, taken_at, position in the post, post_url, shortcode, username and the media, post and account uuids.",
        category: "Instagram",
        icon: "hero-camera",
        kind: :trigger,
        poll: {__MODULE__, :poll_media},
        wake: PhoenixKitInstagram.Events.topic(),
        settings: [
          @accounts,
          %{key: "kinds", label: "Kinds", type: :select, default: "any",
            options: [{"Photos and videos", "any"}, {"Photos", "photo"}, {"Videos", "video"}]},
          @start,
          %{key: "batch", label: "At most per minute", type: :integer, default: 50, advanced: true}
        ],
        sample: sample_media()
      },
      %{
        key: "instagram.new_post",
        name: "New Instagram post",
        description: "Starts a run for each Instagram post copied in, with its photos and videos as a list.",
        details: "Where the data comes from: the same copies as New Instagram media (the Instagram module's followed accounts, copied into the Media library), but one run per post instead of one per photo.\n\nThe run starts with the post (caption, post_url, shortcode, taken_at, username, account and post uuids) and media: a list of its photos and videos, each with the fields New Instagram media gives. Put a For each after it to handle every photo of a carousel.",
        category: "Instagram",
        icon: "hero-photo",
        kind: :trigger,
        poll: {__MODULE__, :poll_posts},
        wake: PhoenixKitInstagram.Events.topic(),
        settings: [@accounts, @start, %{key: "batch", label: "At most per minute", type: :integer, default: 20, advanced: true}],
        sample: Map.put(sample_post(), "media", [sample_media()])
      },
      %{
        key: "instagram.get_post",
        name: "Get Instagram post",
        description: "Adds the whole post a photo or video belongs to: caption, account, every photo.",
        details: "Looks up, in the Instagram module's copies, the post a photo or video belongs to. Give it a media uuid ({{ media_uuid }}, which New Instagram media provides). It adds the post (caption, post_url, taken_at), its account and every photo and video of the post, under post. Nothing is fetched from Instagram itself.",
        category: "Instagram",
        icon: "hero-magnifying-glass",
        run: {__MODULE__, :run_get_post},
        settings: [
          %{key: "media_uuid", label: "Media", type: :template, default: "{{ media_uuid }}"},
          %{key: "output_key", label: "Put the post in", type: :string, default: "post", advanced: true}
        ]
      }
    ]
  end

  # ── triggers ──

  def poll_media(settings, cursor, _ctx) do
    base =
      from(m in Media,
        join: p in Post,
        on: p.uuid == m.post_uuid,
        join: a in Account,
        on: a.uuid == m.account_uuid,
        where: not is_nil(m.file_uuid)
      )
      |> filter_accounts(settings["accounts"])
      |> filter_kind(settings["kinds"])

    poll(base, settings, cursor, 50, fn {m, p, a} ->
      %{key: "instagram:media:#{m.uuid}", title: "@#{a.username} #{p.shortcode || ""} ##{m.position}", data: media_item(m, p, a)}
    end)
  end

  def poll_posts(settings, cursor, _ctx) do
    base =
      from(p in Post, join: a in Account, on: a.uuid == p.account_uuid, select: {p, p, a})
      |> filter_accounts(settings["accounts"])

    poll(base, settings, cursor, 20, fn {p, _, a} ->
      media =
        repo().all(from(m in Media, where: m.post_uuid == ^p.uuid and not is_nil(m.file_uuid), order_by: m.position))
        |> Enum.map(&media_item(&1, p, a))

      %{key: "instagram:post:#{p.uuid}", title: "@#{a.username} #{p.shortcode || ""}", data: Map.put(post_item(p, a), "media", media)}
    end)
  end

  # Rows after the cursor (uuids are time-ordered), oldest first. On the
  # first poll with start = "new" nothing runs: the cursor moves to the newest.
  defp poll(base, settings, cursor, default_batch, to_item) do
    batch = settings["batch"] || default_batch

    if cursor == nil and settings["start"] != "all" do
      newest =
        base
        |> exclude(:select)
        |> exclude(:order_by)
        |> order_by([x], desc: x.uuid)
        |> limit(1)
        |> select([x], x.uuid)
        |> repo().one()

      {:ok, [], newest || ""}
    else
      rows =
        base
        |> then(fn q -> if cursor in [nil, ""], do: q, else: where(q, [x], x.uuid > ^cursor) end)
        |> order_by([x], asc: x.uuid)
        |> limit(^batch)
        |> select_rows()
        |> repo().all()

      case rows do
        [] -> {:ok, [], cursor || ""}
        rows -> {:ok, Enum.map(rows, to_item), rows |> List.last() |> elem(0) |> Map.get(:uuid)}
      end
    end
  end

  defp select_rows(%Ecto.Query{select: nil} = q), do: select(q, [m, p, a], {m, p, a})
  defp select_rows(q), do: q

  defp filter_accounts(q, name) when is_binary(name) and name != "",
    do: filter_accounts(q, String.split(name, ~r/[\s,]+/, trim: true))

  defp filter_accounts(q, list) when is_list(list) and list != [] do
    names = Enum.map(list, &(&1 |> to_string() |> String.trim_leading("@") |> String.downcase()))
    where(q, [..., a], fragment("lower(?)", a.username) in ^names)
  end

  defp filter_accounts(q, _), do: q

  defp filter_kind(q, kind) when kind in ["photo", "video"], do: where(q, [m], m.kind == ^kind)
  defp filter_kind(q, _), do: q

  # ── actions ──

  def run_get_post(_input, s, _ctx) do
    with uuid when is_binary(uuid) <- s["media_uuid"],
         {:ok, uuid} <- Ecto.UUID.cast(uuid),
         %Media{} = m <- repo().get(Media, uuid),
         %Post{} = p <- repo().get(Post, m.post_uuid),
         %Account{} = a <- repo().get(Account, p.account_uuid) do
      media =
        repo().all(from(x in Media, where: x.post_uuid == ^p.uuid, order_by: x.position))
        |> Enum.map(&media_item(&1, p, a))

      {:ok, Map.put(post_item(p, a), "media", media)}
    else
      _ -> {:error, {:fatal, :instagram_media_not_found}}
    end
  end

  # ── items ──

  defp media_item(m, p, a) do
    Map.merge(post_item(p, a), %{
      "media_uuid" => m.uuid,
      "file_uuid" => m.file_uuid,
      "poster_file_uuid" => m.poster_file_uuid,
      "kind" => m.kind,
      "position" => m.position,
      "caption" => m.caption || p.caption,
      "alt_text" => m.alt_text,
      "width" => m.width,
      "height" => m.height,
      "duration_ms" => m.duration_ms,
      "taken_at" => m.taken_at && DateTime.to_iso8601(m.taken_at)
    })
  end

  defp post_item(p, a) do
    %{
      "post_uuid" => p.uuid,
      "post_kind" => p.kind,
      "shortcode" => p.shortcode,
      "post_url" => p.shortcode && "https://www.instagram.com/p/#{p.shortcode}/",
      "caption" => p.caption,
      "taken_at" => p.taken_at && DateTime.to_iso8601(p.taken_at),
      "account_uuid" => a.uuid,
      "username" => a.username,
      "owner_ref" => a.owner_ref
    }
  end

  defp sample_post do
    %{
      "post_uuid" => "01936f3e-0000-7000-8000-000000000001",
      "shortcode" => "C0ffee",
      "post_url" => "https://www.instagram.com/p/C0ffee/",
      "caption" => "Golden hour in the old town",
      "username" => "sample_studio"
    }
  end

  defp sample_media do
    Map.merge(sample_post(), %{
      "media_uuid" => "01936f3e-0000-7000-8000-000000000002",
      "file_uuid" => "01936f3e-0000-7000-8000-000000000003",
      "kind" => "photo",
      "position" => 1,
      "width" => 1080,
      "height" => 1350
    })
  end

  defp repo, do: PhoenixKit.RepoHelper.repo()
end
