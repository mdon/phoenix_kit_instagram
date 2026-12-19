defmodule PhoenixKitInstagram.Providers.Sample do
  @moduledoc """
  A stand-in provider for development and demos: three made-up accounts whose
  posts are public sample photos (Lorem Picsum, Unsplash photographers) and
  short sample videos, so the crawler, the media library and everything
  listening to `PhoenixKitInstagram.Events` work without an API key.

      # config/dev.exs
      config :phoenix_kit_instagram, provider: PhoenixKitInstagram.Providers.Sample

  The accounts are `sample_studio` (photos), `sample_motion` (videos and
  photos) and `sample_mixed` (carousels and photos). Every account answers
  with the same posts each time, newest first, so a visit after the first one
  finds nothing new, as with a quiet real account. To simulate a busy account,
  set `config :phoenix_kit_instagram, sample_extra_posts: n` (default 0): every
  visit then finds `n` brand-new posts per account, dated now.

  It makes no network calls itself; the module's media store downloads the
  file URLs, so a host without internet access gets download errors, not
  crashes.
  """

  @behaviour PhoenixKitInstagram.Provider

  @accounts %{
    "sample_studio" => %{id: "9000000001", name: "Sample Studio", seed: 0},
    "sample_motion" => %{id: "9000000002", name: "Sample Motion", seed: 1},
    "sample_mixed" => %{id: "9000000003", name: "Sample Mixed", seed: 2}
  }

  # Lorem Picsum ids of photographs (landscapes, portraits, still life, city).
  @photo_ids [
    10, 1015, 1016, 1018, 1020, 1024, 1025, 1035, 1036, 1039, 1043, 1050, 1062,
    1069, 1074, 1080, 110, 129, 137, 164, 177, 188, 200, 237, 250, 274, 29, 306,
    319, 342, 357, 366, 399, 433, 469, 488, 523, 64, 65, 91
  ]

  @videos [
    "https://download.samplelib.com/mp4/sample-5s.mp4",
    "https://test-videos.co.uk/vids/bigbuckbunny/mp4/h264/360/Big_Buck_Bunny_360_10s_1MB.mp4",
    "https://download.samplelib.com/mp4/sample-10s.mp4"
  ]

  @captions [
    "Golden hour on the coast. Shot by @sample_studio for @northwind_agency #editorial #landscape",
    "Quiet morning, long exposure. #photography #minimal",
    "Behind the scenes of our new campaign with @acme_brand. Styling @jane_styles",
    "Portrait session in natural light. #portrait #35mm",
    "City lines after the rain. #architecture #street",
    "Still life study, part three. #stilllife #studio",
    "On set: motion test for the spring lookbook. #bts #film",
    "A few frames from last week's shoot. Swipe for more →"
  ]

  @posts_per_account 8
  @page_size 4

  @impl true
  def fetch_profile(_conn, username_or_id) do
    case find_account(username_or_id) do
      {username, account} -> {:ok, profile(username, account), 1}
      nil -> {:error, :not_found, 1}
    end
  end

  @impl true
  def fetch_posts(_conn, instagram_id, cursor) do
    case Enum.find(@accounts, fn {_u, a} -> a.id == instagram_id end) do
      nil ->
        {:error, :not_found, 1}

      {username, account} ->
        all = posts(username, account)
        offset = parse_cursor(cursor)
        page = Enum.slice(all, offset, @page_size)
        next = if offset + @page_size < length(all), do: Integer.to_string(offset + @page_size)
        {:ok, %{posts: page, next_cursor: next}, 1}
    end
  end

  @impl true
  def fetch_post(_conn, shortcode_or_url) do
    shortcode = shortcode_or_url |> String.trim_trailing("/") |> String.split("/") |> List.last()

    Enum.find_value(@accounts, {:error, :not_found, 1}, fn {username, account} ->
      case Enum.find(posts(username, account), &(&1.shortcode == shortcode)) do
        nil -> nil
        post -> {:ok, post, profile(username, account), 1}
      end
    end)
  end

  @doc "The usernames this provider knows."
  def usernames, do: Map.keys(@accounts) |> Enum.sort()

  defp find_account(username_or_id) do
    key = username_or_id |> String.trim() |> String.trim_leading("@") |> String.downcase()

    Enum.find(@accounts, fn {username, account} -> username == key or account.id == key end)
  end

  defp profile(username, account) do
    %{
      instagram_id: account.id,
      username: username,
      full_name: account.name,
      is_private: false,
      profile_pic_url: photo_url(Enum.at(@photo_ids, account.seed), 320, 320),
      profile_pic_id: "sample-pic-#{account.id}"
    }
  end

  defp parse_cursor(nil), do: 0

  defp parse_cursor(cursor) do
    case Integer.parse(cursor) do
      {n, ""} when n >= 0 -> n
      _ -> 0
    end
  end

  defp posts(username, account) do
    extra = Application.get_env(:phoenix_kit_instagram, :sample_extra_posts, 0)
    count = @posts_per_account + extra
    # A fixed anchor keeps the base posts identical between visits; extra posts
    # are dated now so they sort first and are new.
    anchor = ~U[2026-12-01 12:00:00Z]

    for i <- 0..(count - 1) do
      taken_at =
        if i < extra,
          do: DateTime.utc_now() |> DateTime.add(-i * 60, :second) |> DateTime.truncate(:second),
          else: DateTime.add(anchor, -(i - extra) * 86_400, :second)

      post(username, account, i, extra, taken_at)
    end
  end

  defp post(username, account, i, extra, taken_at) do
    n = account.seed * 13 + i
    tag = if i < extra, do: "x#{i}-#{DateTime.to_unix(taken_at)}", else: "#{i - extra}"
    id = "#{account.id}#{String.pad_leading(Integer.to_string(:erlang.phash2(tag, 1_000_000)), 6, "0")}"
    shortcode = "S#{account.seed}#{tag}" |> String.replace(~r/[^A-Za-z0-9]/, "")
    kind = kind_for(username, i)
    frames = frames(kind, id, n)

    %{
      instagram_id: id,
      shortcode: shortcode,
      kind: kind,
      taken_at: taken_at,
      caption: Enum.at(@captions, rem(n, length(@captions))),
      frames_expected: length(frames),
      frames: frames
    }
  end

  defp kind_for("sample_motion", i) when rem(i, 2) == 0, do: :video
  defp kind_for("sample_mixed", i) when rem(i, 3) == 0, do: :carousel
  defp kind_for(_username, _i), do: :photo

  defp frames(:photo, id, n), do: [photo_frame(id, n, 0)]

  defp frames(:carousel, id, n), do: for(k <- 0..2, do: photo_frame(id, n + k * 7, k))

  defp frames(:video, id, n) do
    url = Enum.at(@videos, rem(n, length(@videos)))

    [
      %{
        instagram_id: "#{id}v",
        kind: :video,
        url: url,
        poster_url: photo_url(photo_id(n), 1080, 1350),
        width: 640,
        height: 360,
        alt_text: nil,
        caption: nil
      }
    ]
  end

  defp photo_frame(id, n, k) do
    %{
      instagram_id: "#{id}#{k}",
      kind: :photo,
      url: photo_url(photo_id(n), 1080, 1350),
      poster_url: nil,
      width: 1080,
      height: 1350,
      alt_text: "Sample photograph",
      caption: nil
    }
  end

  defp photo_id(n), do: Enum.at(@photo_ids, rem(n, length(@photo_ids)))

  defp photo_url(id, w, h), do: "https://picsum.photos/id/#{id}/#{w}/#{h}.jpg"
end
