defmodule PhoenixKitInstagram.Providers.SocialApi4 do
  @moduledoc """
  The "Social API" scraper on RapidAPI (`social-api4.p.rapidapi.com`), the one
  theagents.club's production crawler uses (`social-api1.php`). No Instagram
  login: the only credential is the RapidAPI key.

  Endpoints, as production calls them:

    * `GET /v1/info?username_or_id_or_url=…` — profile (and the numeric id)
    * `GET /v1.2/posts?username_or_id_or_url=<id>` — the latest posts
    * `GET /v1/post_info?code_or_id_or_url=…` — one post

  Production reads only the first page of posts. Paging passes the answer's
  `pagination_token` back as `pagination_token`; that part has not been tried
  against the live API yet.

  The answers are Instagram's own JSON, so the extra fields (follower counts,
  likes, tagged people, location, co-authors) are read under Instagram's
  names and are nil when an answer leaves them out. The whole item is kept as
  `raw` on the post for anything not read yet.

  Errors: a missing account answers `:not_found`; 401/403 `:unauthorized`
  (key wrong or not subscribed); 429 `:rate_limited`. The plan's remaining
  quota, when RapidAPI sends it, is noted for the Status page.

  Items are told apart by `product_type` as production does: `feed` is a
  photo, `clips` a video, `carousel_container` a carousel. A single post
  fetched by code is told apart by `media_format` (`image`, `video`).
  """

  @behaviour PhoenixKitInstagram.Provider

  @host "social-api4.p.rapidapi.com"

  @impl true
  def fetch_profile(conn, username_or_id) do
    case get(conn, "/v1/info", username_or_id_or_url: username_or_id) do
      {:ok, %{"data" => %{"id" => _} = data}} -> {:ok, profile(data), tries()}
      {:ok, %{"detail" => detail}} -> {:error, provider_error(detail), tries()}
      {:ok, _} -> {:error, :no_profile, tries()}
      {:error, reason} -> {:error, reason, tries()}
    end
  end

  @impl true
  def fetch_posts(conn, instagram_id, cursor) do
    params =
      [username_or_id_or_url: instagram_id] ++
        if(cursor, do: [pagination_token: cursor], else: [])

    case get(conn, "/v1.2/posts", params) do
      {:ok, %{"data" => %{"items" => items}} = body} when is_list(items) ->
        {:ok, %{posts: Enum.flat_map(items, &feed_item/1), next_cursor: next_cursor(body)},
         tries()}

      {:ok, %{"detail" => detail}} ->
        {:error, provider_error(detail), tries()}

      {:ok, _} ->
        {:error, :no_items, tries()}

      {:error, reason} ->
        {:error, reason, tries()}
    end
  end

  @impl true
  def fetch_post(conn, code_or_url) do
    case get(conn, "/v1/post_info", code_or_id_or_url: code_or_url) do
      {:ok, %{"data" => %{"user" => user} = item}} ->
        case single_item(item) do
          [post] -> {:ok, post, profile(user), tries()}
          [] -> {:error, :unsupported_post, tries()}
        end

      {:ok, %{"detail" => detail}} ->
        {:error, provider_error(detail), tries()}

      {:ok, _} ->
        {:error, :no_post, tries()}

      {:error, reason} ->
        {:error, reason, tries()}
    end
  end

  # ── normalising ────────────────────────────────────────────────────────

  @doc false
  def profile(data) do
    %{
      instagram_id: to_s(data["id"] || data["pk"]),
      username: data["username"],
      full_name: data["full_name"],
      is_private: data["is_private"] == true,
      profile_pic_url: data["profile_pic_url_hd"] || data["profile_pic_url"],
      profile_pic_id: to_s(data["profile_pic_id"]),
      biography: data["biography"],
      external_url: data["external_url"],
      is_verified: data["is_verified"] == true,
      category: data["category"] || data["category_name"],
      follower_count: to_int(data["follower_count"]),
      following_count: to_int(data["following_count"]),
      posts_count: to_int(data["media_count"])
    }
  end

  @doc false
  def provider_error(detail) when is_binary(detail) do
    # Only a plain "no such user": "user not authorized" and the like are
    # not a reason to call an account gone.
    if detail =~
         ~r/\b(user|account|profile|username)\s+(was\s+)?not\s+found\b|does not exist|no user found|^not found$/i,
       do: :not_found,
       else: {:provider, detail}
  end

  def provider_error(detail), do: {:provider, inspect(detail)}

  @doc false
  def feed_item(%{"product_type" => "feed"} = item), do: [single(item, :photo)]
  # Stories are not posts (they vanish after a day); an answer mixing one in
  # leaves it out.
  def feed_item(%{"product_type" => "story"}), do: []
  def feed_item(%{"product_type" => "clips"} = item), do: [single(item, :video)]
  def feed_item(%{"product_type" => "carousel_container"} = item), do: carousel(item)
  # Older or other product types (igtv, …): by media_type (1 photo, 2 video,
  # 8 carousel). Anything else (a story that slipped in, an ad) is left out.
  def feed_item(%{"media_type" => 8} = item), do: carousel(item)
  def feed_item(%{"media_type" => 2} = item), do: [single(item, :video)]
  def feed_item(%{"media_type" => 1} = item), do: [single(item, :photo)]
  def feed_item(_), do: []

  # By code: carousel first (it reports media_format "album"), as production does.
  defp single_item(%{"product_type" => "carousel_container"} = item), do: carousel(item)
  defp single_item(%{"media_format" => "image"} = item), do: [single(item, :photo)]
  defp single_item(%{"media_format" => "video"} = item), do: [single(item, :video)]
  defp single_item(_), do: []

  defp single(item, kind) do
    Map.merge(details(item), %{
      instagram_id: to_s(item["id"]),
      shortcode: item["code"],
      kind: kind,
      taken_at: timestamp(item["taken_at"]),
      caption: caption(item["caption"]),
      frames_expected: 1,
      frames: [frame(item, kind, nil)]
    })
  end

  # What every post may carry beyond its pictures.
  defp details(item) do
    location = if is_map(item["location"]), do: item["location"], else: %{}

    %{
      like_count: to_int(item["like_count"]),
      comment_count: to_int(item["comment_count"]),
      view_count: to_int(item["play_count"] || item["view_count"] || item["video_view_count"]),
      location_name: location["name"],
      location_lat: to_float(location["lat"]),
      location_lng: to_float(location["lng"]),
      tagged: usernames(get_in(item, ["usertags", "in"]), ["user", "username"]),
      coauthors: usernames(item["coauthor_producers"], ["username"]),
      pinned: pinned?(item),
      raw: raw(item)
    }
  end

  # The whole answer is kept for what the module doesn't read yet, unless it
  # is unusually large.
  defp raw(item) do
    if byte_size(:erlang.term_to_binary(item)) <= 200_000, do: item, else: nil
  end

  defp usernames(list, path) when is_list(list) do
    list
    |> Enum.map(&(is_map(&1) && get_in(&1, path)))
    |> Enum.filter(&is_binary/1)
    |> Enum.uniq()
  end

  # Absent is nil ("not sent": the stored list is kept), present and empty
  # is [] (removed on Instagram).
  defp usernames(_list, _path), do: nil

  defp pinned?(item) do
    item["is_pinned"] == true or
      match?([_ | _], item["timeline_pinned_user_ids"]) or
      match?([_ | _], item["clips_tab_pinned_user_ids"])
  end

  # A carousel stays one post; its frames keep Instagram's order. A frame has
  # its own caption only when the author used "multiple captions".
  defp carousel(%{"carousel_media" => [_ | _] = media} = item) do
    frames =
      Enum.map(media, fn m ->
        frame(m, if(m["is_video"] == true, do: :video, else: :photo), caption(m["caption"]))
      end)

    frame_tags =
      Enum.flat_map(
        media,
        &(usernames(get_in(&1, ["usertags", "in"]), ["user", "username"]) || [])
      )

    [
      item
      |> details()
      |> Map.update!(:tagged, fn
        nil when frame_tags == [] -> nil
        tags -> Enum.uniq((tags || []) ++ frame_tags)
      end)
      |> Map.merge(%{
        instagram_id: to_s(item["id"]),
        shortcode: item["code"],
        kind: :carousel,
        taken_at: timestamp(item["taken_at"]),
        caption: caption(item["caption"]),
        # What was sent is what can be stored; a carousel announcing more
        # frames than it sent would otherwise never count as complete.
        frames_expected: length(frames),
        frames: frames
      })
    ]
  end

  defp carousel(item) do
    require Logger
    Logger.info("[instagram] carousel #{item["code"]} came without its frames; left out")
    []
  end

  defp frame(m, :video, frame_caption) do
    %{
      instagram_id: to_s(m["id"]),
      kind: :video,
      url: m["video_url"] || best_video(m),
      poster_url: m["thumbnail_url"] || best_candidate(m),
      width: to_int(m["original_width"]),
      height: to_int(m["original_height"]),
      alt_text: m["accessibility_caption"],
      caption: frame_caption,
      duration_ms: duration_ms(m["video_duration"])
    }
  end

  defp frame(m, :photo, frame_caption) do
    %{
      instagram_id: to_s(m["id"]),
      kind: :photo,
      url: m["thumbnail_url"] || best_candidate(m),
      poster_url: nil,
      width: to_int(m["original_width"]),
      height: to_int(m["original_height"]),
      alt_text: m["accessibility_caption"],
      caption: frame_caption
    }
  end

  # Instagram's own shape: candidates largest first.
  defp best_candidate(m) do
    case get_in(m, ["image_versions2", "candidates"]) do
      [%{"url" => url} | _] when is_binary(url) -> url
      _ -> nil
    end
  end

  defp best_video(m) do
    case m["video_versions"] do
      [%{"url" => url} | _] when is_binary(url) -> url
      _ -> nil
    end
  end

  defp next_cursor(body) do
    case body["pagination_token"] || get_in(body, ["data", "pagination_token"]) do
      token when is_binary(token) and token != "" -> token
      _ -> nil
    end
  end

  # An empty caption is none: a carousel frame then shows the post's.
  defp caption(%{"text" => text}) when is_binary(text),
    do: if(String.trim(text) == "", do: nil, else: text)

  defp caption(_), do: nil

  # Instagram gives a video's length in seconds ("video_duration": 14.533).
  defp duration_ms(s) when is_number(s) and s > 0, do: round(s * 1000)

  defp duration_ms(s) when is_binary(s) do
    case Float.parse(s) do
      {f, _} -> duration_ms(f)
      :error -> nil
    end
  end

  defp duration_ms(_), do: nil

  defp timestamp(n) when is_integer(n), do: DateTime.from_unix!(n)

  defp timestamp(s) when is_binary(s) do
    case Integer.parse(s) do
      {n, ""} -> DateTime.from_unix!(n)
      _ -> nil
    end
  end

  defp timestamp(_), do: nil

  defp to_s(nil), do: nil
  defp to_s(v), do: to_string(v)

  defp to_int(n) when is_integer(n), do: n

  defp to_int(s) when is_binary(s) do
    case Integer.parse(s) do
      {n, _} -> n
      :error -> nil
    end
  end

  defp to_int(_), do: nil

  defp to_float(n) when is_number(n), do: n / 1

  defp to_float(s) when is_binary(s) do
    case Float.parse(s) do
      {f, _} -> f
      :error -> nil
    end
  end

  defp to_float(_), do: nil

  # ── HTTP ──────────────────────────────────────────────────────────────

  # The HTTP requests the last call made (a rate-limit retry makes two).
  defp tries, do: Process.get(:instagram_tries, 1)

  defp get(conn, path, params) do
    Process.put(:instagram_tries, 0)

    req =
      Req.new(
        base_url: "https://" <> @host,
        headers: [{"x-rapidapi-host", @host}, {"x-rapidapi-key", conn["api_key"] || ""}],
        receive_timeout: 60_000,
        retry: false,
        # The key travels in a custom header, which Req would carry to
        # another host on a redirect: never follow one.
        redirect: false
      )
      # Tests plug in `Req.Test` here; nothing is set in production.
      |> Req.merge(Application.get_env(:phoenix_kit_instagram, :req_options, []))

    request(req, path, params, 1)
  end

  # A rate limit is often per second: one retry after the wait the API asks
  # for (2 to 10 seconds) before it becomes a hold.
  defp request(req, path, params, retries) do
    Process.put(:instagram_tries, Process.get(:instagram_tries, 0) + 1)

    case Req.get(req, url: path, params: params) do
      {:ok, %{status: 429} = resp} when retries > 0 ->
        Process.sleep(retry_after(resp))
        request(req, path, params, retries - 1)

      {:ok, %{status: status} = resp} when status in 200..499 ->
        note_quota(resp)
        answer({:ok, resp})

      other ->
        answer(other)
    end
  end

  defp retry_after(resp) do
    case Req.Response.get_header(resp, "retry-after") do
      [s | _] ->
        case Integer.parse(s) do
          {n, _} -> (n |> max(2) |> min(10)) * 1000
          :error -> 3000
        end

      _ ->
        2000 + :rand.uniform(3000)
    end
  end

  defp answer(result) do
    case result do
      {:ok, %{status: 200, body: body}} when is_map(body) -> {:ok, body}
      {:ok, %{status: 200}} -> {:error, :bad_body}
      {:ok, %{status: 429}} -> {:error, :rate_limited}
      {:ok, %{status: status}} when status in [401, 403] -> {:error, :unauthorized}
      {:ok, %{status: 404}} -> {:error, :not_found}
      {:ok, %{status: status}} -> {:error, {:http, status}}
      {:error, exception} -> {:error, {:transport, Exception.message(exception)}}
    end
  end

  # RapidAPI sends the plan's quota on every answer.
  defp note_quota(%{headers: headers}) do
    remaining = header(headers, "x-ratelimit-requests-remaining")
    limit = header(headers, "x-ratelimit-requests-limit")

    if remaining, do: PhoenixKitInstagram.Quota.note(remaining, limit)
  end

  defp header(headers, name) do
    case Map.get(headers, name) do
      [v | _] -> to_int(v)
      v when is_binary(v) -> to_int(v)
      _ -> nil
    end
  end
end
