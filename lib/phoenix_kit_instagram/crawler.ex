defmodule PhoenixKitInstagram.Crawler do
  @moduledoc """
  One visit to one account, and one post fetched by URL.

  A visit reads the profile (numeric id, private flag, picture), then pages
  through the newest posts until it reaches what it already has: a page
  ending in a stored post, or in one older than the newest stored. Pinned
  posts at the top of a feed don't stop it. Production reads only the first
  page, so posts made while its crawler was stopped are lost; paging back
  catches up instead.

  When `max_pages` (or the budget, or an error) cuts a walk short, the place
  is kept on the account (`backfill_cursors`) and the next visits go on from
  there after reading the newest page, until the gap is closed.

  Every visit is written to the fetch log with the API calls it used. The
  daily call budget is checked before a visit and before each page; visits
  running at the same time can still go over it by a few calls.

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
    Process.put(:instagram_calls, 0)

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
          log(account, "account", started, "error", 0, 0, calls_so_far(), inspect(reason))
          {:error, reason}
      end
    else
      {:error, reason} ->
        # A hold, a missing connection or a spent budget is not this
        # account's fault: nothing is held against it, and it is due again
        # as soon as the crawler can go on.
        Accounts.make_due(account)
        {:error, reason}
    end
  end

  defp do_visit(account, provider, conn, started) do
    {result, calls} =
      with {:ok, profile, c1} <-
             counted(provider.fetch_profile(conn, account.instagram_id || account.username)),
           {:ok, walk, c2} <- posts_of(account, profile, provider, conn) do
        {{:ok, profile, walk}, c1 + c2}
      else
        {:error, reason, calls} -> {{:error, reason}, calls}
      end

    case result do
      {:ok, profile, walk} ->
        {new_posts, media_uuids, errors} = Importer.import_posts(account, walk.posts)
        Importer.update_metrics(walk.known)
        picture = maybe_store_picture(account, profile)
        old_picture = account.profile_picture_file_uuid

        # Every frame failed to store (storage down, no uploader…): the
        # posts are not lost, they are fetched again, but the visit failed.
        if new_posts == 0 and media_uuids == [] and errors != [] and
             Enum.all?(errors, &match?({_, :no_frame_stored}, &1)) do
          reason = {:storage, length(errors)}
          Accounts.record_failure(account, reason)
          log(account, "account", started, "error", 0, 0, calls, inspect(reason))
          {:error, reason}
        else
          finish_visit(
            account,
            profile,
            walk,
            picture,
            old_picture,
            {new_posts, media_uuids, errors},
            calls,
            started
          )
        end

      {:error, reason} ->
        # `hold/2` answers nil for a first refused key, which counts against
        # this account until a second account meets it too.
        if Hold.crawler_wide?(reason) and Hold.hold(reason, account.uuid) do
          Accounts.make_due(account)
          log(account, "account", started, "held", 0, 0, calls, inspect(reason))
        else
          Accounts.record_failure(account, reason)
          log(account, "account", started, "error", 0, 0, calls, inspect(reason))
        end

        {:error, reason}
    end
  end

  defp finish_visit(account, profile, walk, picture, old_picture, counts, calls, started) do
    case record_visit(account, profile, walk, picture) do
      {:ok, account} ->
        finish_recorded(account, profile, walk, old_picture, counts, calls, started)

      # Removed while it was being visited: its rows went with it.
      {:error, :account_gone} ->
        log(
          nil,
          "account",
          started,
          "skipped",
          0,
          0,
          calls,
          "removed during the visit",
          account.username
        )

        {:error, :account_gone}
    end
  end

  defp record_visit(account, profile, walk, picture) do
    Accounts.record_success(
      account,
      picture
      |> Map.merge(%{
        instagram_id: profile.instagram_id,
        full_name: profile.full_name,
        is_private: profile.is_private,
        username: new_username(account, profile.username),
        backfill_cursors: walk.cursors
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
  end

  defp finish_recorded(
         account,
         profile,
         walk,
         old_picture,
         {new_posts, media_uuids, errors},
         calls,
         started
       ) do
    Accounts.record_stats(account, profile)

    # A crawler-wide error on a later page: what came before is kept, and
    # the crawler holds.
    if walk.stop_reason && Hold.crawler_wide?(walk.stop_reason),
      do: Hold.hold(walk.stop_reason, account.uuid)

    # The old picture goes once no row points at it any more.
    if old_picture && old_picture != account.profile_picture_file_uuid,
      do: MediaStore.delete([old_picture])

    {:ok, account} = Accounts.refresh_media_count(account)

    notes =
      [
        if(errors != [], do: inspect(Enum.take(errors, 5))),
        walk.stop_reason && "stopped: #{inspect(walk.stop_reason)}"
      ]
      |> Enum.reject(&is_nil/1)

    log(
      account,
      "account",
      started,
      "ok",
      new_posts,
      length(media_uuids),
      calls,
      if(notes == [], do: nil, else: Enum.join(notes, "; "))
    )

    # After the log, so a listener reading the latest fetch sees this visit.
    Events.new_media(account, media_uuids)

    {:ok,
     %{
       new_posts: new_posts,
       new_media: length(media_uuids),
       calls: calls,
       errors: errors,
       gaps: length(walk.cursors)
     }}
  end

  # Instagram renamed the account to a name another followed row already
  # has: keep ours (the two rows are the same account; staff decide).
  defp new_username(account, nil), do: account.username

  defp new_username(account, name) do
    norm = Account.normalize_username(name)

    case Accounts.get_by_username(norm) do
      %Account{uuid: uuid} when uuid != account.uuid ->
        Logger.warning(
          "[instagram] @#{account.username} is now @#{norm}, which is followed separately"
        )

        account.username

      _ ->
        norm
    end
  end

  # A private account shows no posts: nothing to page through.
  defp posts_of(_account, %{is_private: true}, _provider, _conn),
    do: {:ok, %{posts: [], known: [], cursors: [], stop_reason: nil}, 0}

  defp posts_of(account, profile, provider, conn) do
    budget = budget_left()
    newest = Importer.newest_taken_at(account)
    # Only the walk from the newest page stops at "older than the newest
    # stored": a gap being filled is older than that by definition, and stops
    # only at a post it has.
    walk = fn
      nil, b -> walk(account, provider, conn, profile.instagram_id, newest, nil, b)
      gap, b -> walk(account, provider, conn, profile.instagram_id, nil, gap, b)
    end

    case walk.(nil, budget) do
      {:error, reason, calls} ->
        {:error, reason, calls}

      {:ok, head} ->
        cursors = account.backfill_cursors || []

        # The newest page is read first. Then, if the head walk ended
        # normally, the oldest gap left by an earlier visit goes on.
        {posts, known, cursors, calls, stop} =
          case {head.outcome, cursors} do
            {:done, [gap | rest]} ->
              {:ok, back} = walk.(gap, minus(budget, head.calls))

              rest =
                case back.outcome do
                  :done -> rest
                  {:cut, c} -> [c | rest]
                  {:stopped, c, _} -> [c | rest]
                end

              {head.posts ++ back.posts, head.known ++ back.known, rest, head.calls + back.calls,
               stop_reason(back.outcome)}

            {:done, []} ->
              {head.posts, head.known, [], head.calls, nil}

            {{:cut, c}, _} ->
              {head.posts, head.known, Enum.take([c | cursors], 5), head.calls, nil}

            {{:stopped, c, reason}, _} ->
              {head.posts, head.known, Enum.take([c | cursors], 5), head.calls, reason}
          end

        {:ok, %{posts: posts, known: known, cursors: cursors, stop_reason: stop}, calls}
    end
  end

  defp stop_reason({:stopped, _, reason}), do: reason
  defp stop_reason(_), do: nil

  # Pages from `start` (nil = the newest), at most `max_pages` and the call
  # budget. Answers `{:ok, %{posts, known, calls, outcome}}`, where outcome is
  # `:done` (reached stored posts or the end), `{:cut, cursor}` (pages or
  # budget ran out) or `{:stopped, cursor, reason}` (a page failed); or
  # `{:error, reason, calls}` when the very first page of the newest failed.
  defp walk(account, provider, conn, instagram_id, newest, start, budget) do
    Enum.reduce_while(
      1..Config.max_pages(),
      %{posts: [], known: [], calls: 0, cursor: start, outcome: nil},
      fn _, st ->
        if budget != :infinity and st.calls >= budget do
          {:halt, %{st | outcome: {:cut, st.cursor}}}
        else
          case counted(provider.fetch_posts(conn, instagram_id, st.cursor)) |> posts_error() do
            {:ok, %{posts: posts, next_cursor: next}, c} ->
              known_ids = Importer.known_ids(account, posts)
              {seen, new} = Enum.split_with(posts, &MapSet.member?(known_ids, &1.instagram_id))
              st = %{st | posts: st.posts ++ new, known: st.known ++ seen, calls: st.calls + c}

              cond do
                reached_stored?(posts, known_ids, newest) or is_nil(next) ->
                  {:halt, %{st | outcome: :done}}

                true ->
                  {:cont, %{st | cursor: next}}
              end

            {:error, reason, c}
            when is_nil(start) and st.posts == [] and st.known == [] and st.cursor == nil ->
              {:halt, {:error, reason, st.calls + c}}

            # A later page failing keeps what the earlier pages gave; the
            # place is kept to try again.
            {:error, reason, c} ->
              {:halt, %{st | calls: st.calls + c, outcome: {:stopped, st.cursor, reason}}}
          end
        end
      end
    )
    |> case do
      {:error, _, _} = error -> error
      %{outcome: nil} = st -> {:ok, %{st | outcome: {:cut, st.cursor}}}
      st -> {:ok, st}
    end
  end

  # The profile was found, so a "not found" from the posts listing is not the
  # account being gone (an endpoint moved, a provider hiccup).
  defp posts_error({:error, :not_found, c}), do: {:error, :posts_not_found, c}
  defp posts_error(other), do: other

  @doc false
  # The walk has reached what is already stored when the page's last post is
  # stored, or older than the newest stored one. Pinned posts sit at the top
  # of a feed, so a stored (pinned) post first on the page does not count.
  # A page that parsed to nothing (only unsupported kinds) goes on.
  def reached_stored?([], _known_ids, _newest), do: false

  def reached_stored?(posts, known_ids, newest) do
    last = List.last(posts)

    MapSet.member?(known_ids, last.instagram_id) or
      (newest != nil and last.taken_at != nil and DateTime.compare(last.taken_at, newest) != :gt)
  end

  # Notes the calls a provider answer used, so a crash still logs them.
  defp counted({:ok, _, c} = r) when is_integer(c), do: add_calls(c, r)
  defp counted({:error, _, c} = r) when is_integer(c), do: add_calls(c, r)
  defp counted(other), do: other

  defp add_calls(c, result) do
    Process.put(:instagram_calls, calls_so_far() + c)
    result
  end

  defp calls_so_far, do: Process.get(:instagram_calls, 0)

  defp minus(:infinity, _), do: :infinity
  defp minus(n, m), do: max(n - m, 0)

  # Calls left today, or :infinity without a budget.
  defp budget_left do
    case Config.daily_call_budget() do
      b when b > 0 -> max(b - Accounts.calls_today(), 0)
      _ -> :infinity
    end
  end

  # An account that keeps no files keeps no picture either.
  defp maybe_store_picture(%Account{store_files: false}, _profile), do: %{}

  # The picture is stored again only when Instagram's picture id changed (a
  # provider that sends no id: only when there is none stored yet).
  defp maybe_store_picture(account, %{profile_pic_url: url, profile_pic_id: pic_id})
       when is_binary(url) and url != "" do
    if account.profile_picture_file_uuid &&
         (is_nil(pic_id) or pic_id == account.profile_picture_id) do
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
          if Hold.crawler_wide?(reason), do: Hold.hold(reason)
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
