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

  Items are told apart by `product_type` as production does: `feed` is a
  photo, `clips` a video, `carousel_container` a carousel. A single post
  fetched by code is told apart by `media_format` (`image`, `video`).
  """

  @behaviour PhoenixKitInstagram.Provider

  @host "social-api4.p.rapidapi.com"

  @impl true
  def fetch_profile(conn, username_or_id) do
    case get(conn, "/v1/info", username_or_id_or_url: username_or_id) do
      {:ok, %{"data" => %{"id" => _} = data}} -> {:ok, profile(data), 1}
      {:ok, %{"detail" => detail}} -> {:error, {:provider, detail}, 1}
      {:ok, _} -> {:error, :no_profile, 1}
      {:error, reason} -> {:error, reason, 1}
    end
  end

  @impl true
  def fetch_posts(conn, instagram_id, cursor) do
    params =
      [username_or_id_or_url: instagram_id] ++
        if(cursor, do: [pagination_token: cursor], else: [])

    case get(conn, "/v1.2/posts", params) do
      {:ok, %{"data" => %{"items" => items}} = body} when is_list(items) ->
        {:ok, %{posts: Enum.flat_map(items, &feed_item/1), next_cursor: next_cursor(body)}, 1}

      {:ok, %{"detail" => detail}} ->
        {:error, {:provider, detail}, 1}

      {:ok, _} ->
        {:error, :no_items, 1}

      {:error, reason} ->
        {:error, reason, 1}
    end
  end

  @impl true
  def fetch_post(conn, code_or_url) do
    case get(conn, "/v1/post_info", code_or_id_or_url: code_or_url) do
      {:ok, %{"data" => %{"user" => user} = item}} ->
        case single_item(item) do
          [post] -> {:ok, post, profile(user), 1}
          [] -> {:error, :unsupported_post, 1}
        end

      {:ok, %{"detail" => detail}} ->
        {:error, {:provider, detail}, 1}

      {:ok, _} ->
        {:error, :no_post, 1}

      {:error, reason} ->
        {:error, reason, 1}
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
      profile_pic_id: to_s(data["profile_pic_id"])
    }
  end

  @doc false
  def feed_item(%{"product_type" => "feed"} = item), do: [single(item, :photo)]
  def feed_item(%{"product_type" => "clips"} = item), do: [single(item, :video)]
  def feed_item(%{"product_type" => "carousel_container"} = item), do: carousel(item)
  def feed_item(_), do: []

  # By code: carousel first (it reports media_format "album"), as production does.
  defp single_item(%{"product_type" => "carousel_container"} = item), do: carousel(item)
  defp single_item(%{"media_format" => "image"} = item), do: [single(item, :photo)]
  defp single_item(%{"media_format" => "video"} = item), do: [single(item, :video)]
  defp single_item(_), do: []

  defp single(item, kind) do
    %{
      instagram_id: to_s(item["id"]),
      shortcode: item["code"],
      kind: kind,
      taken_at: timestamp(item["taken_at"]),
      caption: caption(item["caption"]),
      frames_expected: 1,
      frames: [frame(item, kind, nil)]
    }
  end

  # A carousel stays one post; its frames keep Instagram's order. A frame has
  # its own caption only when the author used "multiple captions".
  defp carousel(%{"carousel_media" => [_ | _] = media} = item) do
    frames =
      Enum.map(media, fn m ->
        frame(m, if(m["is_video"] == true, do: :video, else: :photo), caption(m["caption"]))
      end)

    [
      %{
        instagram_id: to_s(item["id"]),
        shortcode: item["code"],
        kind: :carousel,
        taken_at: timestamp(item["taken_at"]),
        caption: caption(item["caption"]),
        frames_expected: max(to_int(item["carousel_media_count"]) || 0, length(frames)),
        frames: frames
      }
    ]
  end

  defp carousel(_), do: []

  defp frame(m, :video, frame_caption) do
    %{
      instagram_id: to_s(m["id"]),
      kind: :video,
      url: m["video_url"],
      poster_url: m["thumbnail_url"],
      width: to_int(m["original_width"]),
      height: to_int(m["original_height"]),
      alt_text: m["accessibility_caption"],
      caption: frame_caption
    }
  end

  defp frame(m, :photo, frame_caption) do
    %{
      instagram_id: to_s(m["id"]),
      kind: :photo,
      url: m["thumbnail_url"],
      poster_url: nil,
      width: to_int(m["original_width"]),
      height: to_int(m["original_height"]),
      alt_text: m["accessibility_caption"],
      caption: frame_caption
    }
  end

  defp next_cursor(body) do
    case body["pagination_token"] || get_in(body, ["data", "pagination_token"]) do
      token when is_binary(token) and token != "" -> token
      _ -> nil
    end
  end

  defp caption(%{"text" => text}) when is_binary(text), do: text
  defp caption(_), do: nil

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

  # ── HTTP ──────────────────────────────────────────────────────────────

  defp get(conn, path, params) do
    req =
      Req.new(
        base_url: "https://" <> @host,
        headers: [{"x-rapidapi-host", @host}, {"x-rapidapi-key", conn["api_key"] || ""}],
        receive_timeout: 60_000,
        retry: false
      )
      # Tests plug in `Req.Test` here; nothing is set in production.
      |> Req.merge(Application.get_env(:phoenix_kit_instagram, :req_options, []))

    case Req.get(req, url: path, params: params) do
      {:ok, %{status: 200, body: body}} when is_map(body) -> {:ok, body}
      {:ok, %{status: 200}} -> {:error, :bad_body}
      {:ok, %{status: 429}} -> {:error, :rate_limited}
      {:ok, %{status: status}} when status in [401, 403] -> {:error, :unauthorized}
      {:ok, %{status: status}} -> {:error, {:http, status}}
      {:error, exception} -> {:error, {:transport, Exception.message(exception)}}
    end
  end
end
