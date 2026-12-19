defmodule PhoenixKitInstagram.Crawler do
  @moduledoc """
  One visit to one account, and one post fetched by URL.

  A visit reads the profile (numeric id, private flag, picture), then pages
  through the newest posts until it meets one it already has, or reaches
  `max_pages`. Production reads only the first page, so posts made while its
  crawler was stopped are lost; paging back catches up instead.

  Every visit is written to the fetch log with the API calls it used, and the
  daily call budget is checked before a visit starts.

  A private account's posts can't be read: its profile is still refreshed,
  and it is looked at again after `private_recheck_days`. Trouble that is not
  the account's fault (key refused, rate limit) holds the whole crawler
  (`PhoenixKitInstagram.Hold`) instead of counting against the account.
  """

  require Logger

  alias PhoenixKitInstagram.{
    Accounts,
    Alerts,
    Config,
    Connection,
    Events,
    Hold,
    Importer,
    MediaStore
  }

  alias PhoenixKitInstagram.Schemas.Account

  @doc "Visits `account`. Answers `{:ok, summary}` or `{:error, reason}`."
  def visit(%Account{} = account) do
    started = DateTime.utc_now()

    with :ok <- check_hold(),
         :ok <- check_budget(),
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
           {:ok, posts, known, c2} <- posts_of(profile, provider, conn) do
        {{:ok, profile, posts, known}, c1 + c2}
      else
        {:error, reason, calls} -> {{:error, reason}, calls}
      end

    case result do
      {:ok, profile, posts, known} ->
        {new_posts, media_uuids, errors} = Importer.import_posts(account, posts)
        Importer.update_metrics(known)
        picture = maybe_store_picture(account, profile)
        old_picture = account.profile_picture_file_uuid

        {:ok, account} =
          Accounts.record_success(
            account,
            picture
            |> Map.merge(%{
              instagram_id: profile.instagram_id,
              full_name: profile.full_name,
              is_private: profile.is_private,
              username: profile.username || account.username
            })
            |> Map.merge(
              profile
              |> Map.take([
                :biography,
                :external_url,
                :is_verified,
                :category,
                :follower_count,
                :following_count,
                :posts_count
              ])
              |> Map.reject(fn {_, v} -> is_nil(v) end)
            )
          )

        Accounts.record_stats(account, profile)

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
        if Hold.crawler_wide?(reason) do
          until = Hold.hold(reason)
          Accounts.postpone(account, until)
          log(account, "account", started, "held", 0, 0, calls, inspect(reason))
        else
          Accounts.record_failure(account, reason)
          log(account, "account", started, "error", 0, 0, calls, inspect(reason))
        end

        {:error, reason}
    end
  end

  # A private account shows no posts: nothing to page through.
  defp posts_of(%{is_private: true}, _provider, _conn), do: {:ok, [], [], 0}

  defp posts_of(profile, provider, conn), do: collect_posts(provider, conn, profile.instagram_id)

  # Newest first; stop at the first page that holds a post already stored.
  # Answers the new posts and the known ones met on the way (their likes and
  # comments are refreshed).
  defp collect_posts(provider, conn, instagram_id) do
    Enum.reduce_while(1..Config.max_pages(), {[], [], nil, 0}, fn _page,
                                                                  {acc, known, cursor, calls} ->
      case provider.fetch_posts(conn, instagram_id, cursor) do
        {:ok, %{posts: posts, next_cursor: next}, c} ->
          {seen, new} = Enum.split_with(posts, &Importer.known?/1)
          acc = acc ++ new
          known = known ++ seen

          if seen != [] or is_nil(next) or posts == [],
            do: {:halt, {acc, known, nil, calls + c}},
            else: {:cont, {acc, known, next, calls + c}}

        {:error, reason, c} when acc == [] and known == [] ->
          {:halt, {:error, reason, calls + c}}

        # A later page failing still keeps what the earlier pages gave.
        {:error, _reason, c} ->
          {:halt, {acc, known, nil, calls + c}}
      end
    end)
    |> case do
      {:error, reason, calls} -> {:error, reason, calls}
      {posts, known, _cursor, calls} -> {:ok, posts, known, calls}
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
  Fetches what a URL points at:

    * a post or reel URL (or a bare shortcode): that post. Its account must be
      followed, unless `follow: true`, which follows it first. Answers
      `{:ok, account, new_media_uuids}`.
    * a profile URL of a followed account: a visit to it now. Answers
      `{:ok, account, :visit_queued}`.
  """
  def fetch_post(url_or_code, opts \\ []) do
    case profile_username(url_or_code) do
      nil -> fetch_one_post(url_or_code, opts)
      username -> visit_now(username)
    end
  end

  defp visit_now(username) do
    case Accounts.get_by_username(username) do
      nil ->
        {:error, {:not_followed, username}}

      account ->
        {:ok, account} = Accounts.make_due(account)
        PhoenixKitInstagram.Workers.Visit.new_for(account.uuid) |> Oban.insert()
        {:ok, account, :visit_queued}
    end
  end

  @doc "The username in a profile URL (`instagram.com/name/`), or nil for anything else."
  def profile_username(input) do
    case Regex.run(~r"instagram\.com/([A-Za-z0-9._]{1,30})/?(?:\?.*)?$", String.trim(input)) do
      [_, name] when name not in ["p", "reel", "reels", "tv", "stories", "explore"] -> name
      _ -> nil
    end
  end

  defp fetch_one_post(url_or_code, opts) do
    started = DateTime.utc_now()
    code = shortcode(url_or_code)

    with :ok <- check_hold(),
         :ok <- check_budget(),
         {:ok, provider, conn} <- Connection.fetch() do
      case provider.fetch_post(conn, code) do
        {:ok, post, profile, calls} ->
          followed =
            Accounts.get_by_instagram_id(profile.instagram_id) ||
              Accounts.get_by_username(profile.username) ||
              if(opts[:follow], do: follow_for_post(profile, opts))

          case followed do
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

  defp follow_for_post(profile, opts) do
    case Accounts.track(profile.username, actor_uuid: opts[:actor_uuid]) do
      {:ok, account} -> account
      _ -> nil
    end
  end

  defp check_hold, do: if(Hold.held?(), do: {:error, :held}, else: :ok)

  defp check_budget do
    budget = Config.daily_call_budget()

    if budget > 0 and Accounts.calls_today() >= budget do
      Alerts.budget_spent(budget)
      {:error, :daily_budget_spent}
    else
      :ok
    end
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
