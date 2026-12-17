defmodule PhoenixKitInstagram.Crawler do
  @moduledoc """
  One visit to one account, and one post fetched by URL.

  A visit reads the profile (numeric id, private flag, picture), then pages
  through the newest posts until it meets one it already has, or reaches
  `max_pages`. Production reads only the first page, so posts made while its
  crawler was stopped are lost; paging back catches up instead.

  Every visit is written to the fetch log with the API calls it used, and the
  daily call budget is checked before a visit starts.
  """

  require Logger

  alias PhoenixKitInstagram.{Accounts, Config, Connection, Events, Importer, MediaStore}
  alias PhoenixKitInstagram.Schemas.Account

  @doc "Visits `account`. Answers `{:ok, summary}` or `{:error, reason}`."
  def visit(%Account{} = account) do
    started = DateTime.utc_now()

    with :ok <- check_budget(),
         {:ok, provider, conn} <- Connection.fetch() do
      try do
        do_visit(account, provider, conn, started)
      rescue
        # An unexpected crash still counts as this account's failed visit, so
        # it backs off and shows on its page instead of vanishing as a dead job.
        e ->
          reason = {:crash, Exception.message(e) |> String.slice(0, 300)}
          Accounts.record_failure(account, reason)
          log(account, "account", started, "error", 0, 0, 0, inspect(reason))
          {:error, reason}
      end
    else
      {:error, reason} ->
        # A missing connection or a spent budget is not this account's fault:
        # nothing is recorded against it.
        {:error, reason}
    end
  end

  defp do_visit(account, provider, conn, started) do
    {result, calls} =
      with {:ok, profile, c1} <-
             provider.fetch_profile(conn, account.instagram_id || account.username),
           {:ok, posts, c2} <- collect_posts(provider, conn, profile.instagram_id) do
        {{:ok, profile, posts}, c1 + c2}
      else
        {:error, reason, calls} -> {{:error, reason}, calls}
      end

    case result do
      {:ok, profile, posts} ->
        {new_posts, media_uuids, errors} = Importer.import_posts(account, posts)
        picture = maybe_store_picture(account, profile)
        old_picture = account.profile_picture_file_uuid

        {:ok, account} =
          Accounts.record_success(
            account,
            Map.merge(picture, %{
              instagram_id: profile.instagram_id,
              full_name: profile.full_name,
              is_private: profile.is_private,
              username: profile.username || account.username
            })
          )

        # The old picture goes once no row points at it any more.
        if old_picture && old_picture != account.profile_picture_file_uuid,
          do: MediaStore.delete([old_picture])

        {:ok, account} = Accounts.refresh_media_count(account)
        Events.new_media(account, media_uuids)

        log(
          account,
          "account",
          started,
          "ok",
          new_posts,
          length(media_uuids),
          calls,
          if(errors == [], do: nil, else: inspect(Enum.take(errors, 5)))
        )

        {:ok,
         %{new_posts: new_posts, new_media: length(media_uuids), calls: calls, errors: errors}}

      {:error, reason} ->
        Accounts.record_failure(account, reason)
        log(account, "account", started, "error", 0, 0, calls, inspect(reason))
        {:error, reason}
    end
  end

  # Newest first; stop at the first page that holds a post already stored.
  defp collect_posts(provider, conn, instagram_id) do
    Enum.reduce_while(1..Config.max_pages(), {[], nil, 0}, fn _page, {acc, cursor, calls} ->
      case provider.fetch_posts(conn, instagram_id, cursor) do
        {:ok, %{posts: posts, next_cursor: next}, c} ->
          new = Enum.reject(posts, &Importer.known?/1)
          acc = acc ++ new
          met_known? = length(new) < length(posts)

          if met_known? or is_nil(next) or posts == [],
            do: {:halt, {acc, nil, calls + c}},
            else: {:cont, {acc, next, calls + c}}

        {:error, reason, c} when acc == [] ->
          {:halt, {:error, reason, calls + c}}

        # A later page failing still keeps what the earlier pages gave.
        {:error, _reason, c} ->
          {:halt, {acc, nil, calls + c}}
      end
    end)
    |> case do
      {:error, reason, calls} -> {:error, reason, calls}
      {posts, _cursor, calls} -> {:ok, posts, calls}
    end
  end

  # The picture is stored again only when Instagram's picture id changed.
  defp maybe_store_picture(account, %{profile_pic_url: url, profile_pic_id: pic_id})
       when is_binary(url) and url != "" do
    if account.profile_picture_file_uuid && pic_id && pic_id == account.profile_picture_id do
      %{}
    else
      case MediaStore.store(url, :photo, "#{account.username}-avatar") do
        {:ok, uuid} ->
          MediaStore.place(uuid, account, %{
            "title" => "@#{account.username} · profile picture",
            "alt" => "Profile picture of @#{account.username}"
          })

          %{profile_picture_file_uuid: uuid, profile_picture_id: pic_id}

        {:error, reason} ->
          Logger.warning(
            "[instagram] picture of @#{account.username} not stored: #{inspect(reason)}"
          )

          %{}
      end
    end
  end

  defp maybe_store_picture(_account, _profile), do: %{}

  @doc """
  Fetches one post by its URL or shortcode. The post's account must already be
  followed (as in production). Answers `{:ok, account, new_media_uuids}`.
  """
  def fetch_post(url_or_code) do
    started = DateTime.utc_now()
    code = shortcode(url_or_code)

    with :ok <- check_budget(),
         {:ok, provider, conn} <- Connection.fetch() do
      case provider.fetch_post(conn, code) do
        {:ok, post, profile, calls} ->
          case Accounts.get_by_instagram_id(profile.instagram_id) ||
                 Accounts.get_by_username(profile.username) do
            nil ->
              log(
                nil,
                "post",
                started,
                "skipped",
                0,
                0,
                calls,
                "@#{profile.username} is not followed",
                profile.username
              )

              {:error, {:not_followed, profile.username}}

            account ->
              case Importer.import_post(account, post) do
                {:ok, status, uuids} ->
                  {:ok, account} = Accounts.refresh_media_count(account)
                  Events.new_media(account, uuids)

                  log(
                    account,
                    "post",
                    started,
                    "ok",
                    if(status == :new, do: 1, else: 0),
                    length(uuids),
                    calls
                  )

                  {:ok, account, uuids}

                {:error, reason} ->
                  log(account, "post", started, "error", 0, 0, calls, inspect(reason))
                  {:error, reason}
              end
          end

        {:error, reason, calls} ->
          log(nil, "post", started, "error", 0, 0, calls, inspect(reason), code)
          {:error, reason}
      end
    end
  end

  @doc "The shortcode in an Instagram post or reel URL, or the input itself."
  def shortcode(input) do
    input = String.trim(input)

    case Regex.run(
           ~r{instagram\.com/(?:[A-Za-z0-9._]+/)?(?:p|reel|reels|tv)/([A-Za-z0-9_-]+)},
           input
         ) do
      [_, code] -> code
      _ -> input
    end
  end

  defp check_budget do
    budget = Config.daily_call_budget()

    if budget > 0 and Accounts.calls_today() >= budget,
      do: {:error, :daily_budget_spent},
      else: :ok
  end

  defp log(
         account,
         kind,
         started,
         result,
         new_posts,
         new_media,
         calls,
         error \\ nil,
         username \\ nil
       ) do
    Accounts.log_fetch(%{
      account_uuid: account && account.uuid,
      username: (account && account.username) || username,
      kind: kind,
      started_at: started,
      finished_at: DateTime.utc_now(),
      result: result,
      new_posts: new_posts,
      new_media: new_media,
      api_calls: calls,
      error: error && String.slice(error, 0, 1000)
    })
  end
end
