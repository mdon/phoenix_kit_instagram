defmodule PhoenixKitInstagram.Accounts do
  @moduledoc """
  The accounts the module follows: adding and removing them, the schedule, and
  the back-off.

  The host application uses `track/2` and `untrack/1`; `owner_ref` is free text
  it can use to say whose account this is (theagents.club stores the directory
  record there). An account is visited once every `check_interval_hours`. A
  failing account backs off on its own (1×, 2×, 4×, 8×, then 16× the interval)
  and never stops the others.
  """

  import Ecto.Query, except: [update: 2, update: 3]

  alias PhoenixKitInstagram.{Alerts, Config, Events, MediaStore}
  alias PhoenixKitInstagram.Schemas.{Account, AccountStat, Fetch, Media}

  @module "instagram"

  defp repo, do: PhoenixKit.RepoHelper.repo()

  # ── reading ──────────────────────────────────────────────────────────

  def get(uuid), do: repo().get(Account, uuid)

  def get_by_username(username) do
    name = Account.normalize_username(username)
    repo().one(from(a in Account, where: fragment("lower(?)", a.username) == ^name))
  end

  def get_by_instagram_id(nil), do: nil

  def get_by_instagram_id(id),
    do: repo().one(from(a in Account, where: a.instagram_id == ^to_string(id), limit: 1))

  @per_page 50

  @doc """
  A page of accounts. `params`: `q`, `status`, `owner` (the part of
  `owner_ref` before ":", or "none"), `private` ("1"), `stale` (days since the
  last good visit), `page`.
  """
  def list(params \\ %{}) do
    page = max(String.to_integer(to_string(params["page"] || "1")), 1)
    query = filtered(params)

    total = repo().aggregate(query, :count)

    entries =
      query
      |> order_by([a], asc: fragment("lower(?)", a.username))
      |> limit(@per_page)
      |> offset(^((page - 1) * @per_page))
      |> repo().all()

    %{
      entries: entries,
      page: page,
      total: total,
      pages: max(div(total + @per_page - 1, @per_page), 1)
    }
  end

  @doc "The accounts matching `params` (as `list/1`), unpaged, for export."
  def all(params \\ %{}),
    do: params |> filtered() |> order_by([a], asc: a.username) |> repo().all()

  defp filtered(params) do
    from(a in Account)
    |> filter_q(params["q"])
    |> filter_status(params["status"])
    |> filter_owner(params["owner"])
    |> filter_private(params["private"])
    |> filter_stale(params["stale"])
  end

  defp filter_owner(query, o) when o in [nil, ""], do: query

  defp filter_owner(query, "none"),
    do: from(a in query, where: is_nil(a.owner_ref) or a.owner_ref == "")

  defp filter_owner(query, kind), do: from(a in query, where: like(a.owner_ref, ^(kind <> ":%")))

  defp filter_private(query, "1"), do: from(a in query, where: a.is_private)
  defp filter_private(query, _), do: query

  defp filter_stale(query, d) when d in [nil, ""], do: query

  defp filter_stale(query, days) do
    case Integer.parse(to_string(days)) do
      {n, _} when n > 0 ->
        since = DateTime.add(DateTime.utc_now(), -n * 86_400)

        from(a in query,
          where: a.status == "active",
          where: is_nil(a.last_success_at) or a.last_success_at < ^since
        )

      _ ->
        query
    end
  end

  defp filter_q(query, q) when q in [nil, ""], do: query

  defp filter_q(query, q) do
    like = "%" <> String.replace(String.trim(q), ~w(% _ \\), &("\\" <> &1)) <> "%"

    from(a in query,
      where: ilike(a.username, ^like) or ilike(a.full_name, ^like) or ilike(a.owner_ref, ^like)
    )
  end

  defp filter_status(query, s) when s in [nil, ""], do: query
  defp filter_status(query, s), do: from(a in query, where: a.status == ^s)

  @doc "Counts per status, for the filter and the status page."
  def counts do
    from(a in Account, group_by: a.status, select: {a.status, count(a.uuid)})
    |> repo().all()
    |> Map.new()
  end

  @doc "Counts per owner kind (the part of `owner_ref` before \":\"; \"none\" for no owner)."
  def counts_by_owner do
    from(a in Account,
      group_by: fragment("coalesce(nullif(split_part(?, ':', 1), ''), 'none')", a.owner_ref),
      select:
        {fragment("coalesce(nullif(split_part(?, ':', 1), ''), 'none')", a.owner_ref),
         count(a.uuid)}
    )
    |> repo().all()
    |> Map.new()
  end

  @doc "Active accounts whose last good visit is older than 1, 2 and 3 days (or never)."
  def stale_counts do
    now = DateTime.utc_now()

    for days <- [1, 2, 3], into: %{} do
      since = DateTime.add(now, -days * 86_400)

      n =
        repo().aggregate(
          from(a in Account,
            where: a.status == "active",
            where: is_nil(a.last_success_at) or a.last_success_at < ^since
          ),
          :count
        )

      {days, n}
    end
  end

  def private_count,
    do: repo().aggregate(from(a in Account, where: a.is_private), :count)

  @doc "The accounts due for a visit, oldest first."
  def due(limit) do
    now = DateTime.utc_now()

    from(a in Account,
      where: a.status in ["active", "failing"],
      where: is_nil(a.next_check_at) or a.next_check_at <= ^now,
      order_by: [asc_nulls_first: a.next_check_at, asc: a.inserted_at],
      limit: ^limit
    )
    |> repo().all()
  end

  # ── following ────────────────────────────────────────────────────────

  @doc """
  Follows `username` (an `@name`, a profile URL or a bare name). An account
  already followed is returned as it is, with `owner_ref` filled in when it
  had none. Options: `owner_ref:`, `actor_uuid:`.
  """
  def track(username, opts \\ []) do
    case get_by_username(username) do
      %Account{} = account ->
        maybe_set_owner(account, opts[:owner_ref])

      nil ->
        %Account{}
        |> Account.create_changeset(%{username: username, owner_ref: opts[:owner_ref]})
        |> repo().insert()
        |> tap_ok(fn account ->
          log("instagram.account_added", account, opts[:actor_uuid])
          Events.account_changed(account)
        end)
    end
  end

  defp maybe_set_owner(account, owner) when owner in [nil, ""], do: {:ok, account}
  defp maybe_set_owner(%Account{owner_ref: nil} = a, owner), do: update(a, %{owner_ref: owner})
  defp maybe_set_owner(account, _owner), do: {:ok, account}

  @doc """
  Follows many accounts at once: `text` holds usernames or profile URLs,
  separated by new lines, commas or spaces. Answers
  `%{added: [..], existing: [..], invalid: [..]}` (usernames).
  """
  def track_many(text, opts \\ []) do
    text
    |> String.split(~r/[\s,;]+/, trim: true)
    |> Enum.map(&Account.normalize_username/1)
    |> Enum.uniq()
    |> Enum.reduce(%{added: [], existing: [], invalid: []}, fn name, acc ->
      existed = get_by_username(name) != nil

      case track(name, opts) do
        {:ok, a} when existed -> Map.update!(acc, :existing, &[a.username | &1])
        {:ok, a} -> Map.update!(acc, :added, &[a.username | &1])
        {:error, _} -> Map.update!(acc, :invalid, &[name | &1])
      end
    end)
    |> Map.new(fn {k, v} -> {k, Enum.reverse(v)} end)
  end

  @doc """
  Saves an account's own options: `kinds` (a list of `photo`, `video`,
  `carousel`, or nil for the module setting), `interval_hours` (nil for the
  module setting) and `store_files` (false keeps posts and their details but
  downloads no files).
  """
  def update_options(account, attrs, actor_uuid \\ nil) do
    kinds =
      case attrs["kinds"] || attrs[:kinds] do
        nil ->
          nil

        "" ->
          nil

        list when is_list(list) ->
          list |> Enum.filter(&(&1 in ~w(photo video carousel))) |> Enum.join(",")

        s when is_binary(s) ->
          s
      end

    interval =
      case attrs["interval_hours"] || attrs[:interval_hours] do
        v when v in [nil, ""] -> nil
        v -> v |> to_string() |> Integer.parse() |> elem(0) |> max(1) |> min(24 * 30)
      end

    store = (attrs["store_files"] || attrs[:store_files]) not in [false, "false", nil]

    with {:ok, a} <-
           update(account, %{kinds: kinds, interval_hours: interval, store_files: store}) do
      log("instagram.account_options", a, actor_uuid)
      {:ok, a}
    end
  end

  @doc "The kinds of post stored for this account."
  def kinds_for(%Account{kinds: k}) when is_binary(k) and k != "",
    do: String.split(k, ",", trim: true)

  def kinds_for(_account), do: Config.fetch_kinds()

  @doc "Hours between this account's visits."
  def interval_for(%Account{interval_hours: h}) when is_integer(h) and h > 0, do: h
  def interval_for(_account), do: Config.check_interval_hours()

  @doc "Stops following and deletes the account's posts, media rows and stored files."
  def untrack(%Account{} = account, opts \\ []) do
    files =
      from(m in Media,
        where: m.account_uuid == ^account.uuid,
        select: [m.file_uuid, m.poster_file_uuid]
      )
      |> repo().all()
      |> List.flatten()

    with {:ok, deleted} <- repo().delete(account) do
      MediaStore.delete([account.profile_picture_file_uuid | files])
      MediaStore.delete_folder(account.folder_uuid)
      log("instagram.account_removed", account, opts[:actor_uuid])
      Events.account_changed(deleted)
      {:ok, deleted}
    end
  end

  def pause(account, actor_uuid) do
    with {:ok, a} <- update(account, %{status: "paused", paused_by: "staff"}) do
      log("instagram.account_paused", a, actor_uuid)
      {:ok, a}
    end
  end

  @doc "Resumes a paused, failing or gone account and makes it due now."
  def resume(account, actor_uuid) do
    with {:ok, a} <-
           update(account, %{
             status: "active",
             paused_by: nil,
             failure_count: 0,
             last_error: nil,
             next_check_at: nil
           }) do
      log("instagram.account_resumed", a, actor_uuid)
      {:ok, a}
    end
  end

  @doc "The accounts held for `owner_ref`."
  def by_owner(owner_ref),
    do: repo().all(from(a in Account, where: a.owner_ref == ^owner_ref, order_by: a.username))

  @doc """
  Keeps an owner's accounts in step with the host application, in one call:

    * `sync_owner("artist:…", "new.handle")` — follows the handle for this
      owner (an account this sync paused earlier is resumed; one staff paused
      stays paused). The owner's other accounts are paused: an old handle
      keeps its stored media but is no longer visited.
    * `sync_owner("artist:…", nil)` — the owner is gone or unpublished: all
      its accounts are paused, nothing is deleted.

  Answers `{:ok, account | nil}`.
  """
  def sync_owner(owner_ref, handle) when is_binary(owner_ref) do
    current =
      if is_binary(handle) and String.trim(handle) != "" do
        case track(handle, owner_ref: owner_ref) do
          {:ok, %Account{status: "paused", paused_by: "owner"} = a} ->
            {:ok, a} = update(a, %{status: "active", paused_by: nil, next_check_at: nil})
            a

          {:ok, a} ->
            a

          {:error, _} ->
            nil
        end
      end

    for a <- by_owner(owner_ref),
        current == nil or a.uuid != current.uuid,
        a.status != "paused",
        do: update(a, %{status: "paused", paused_by: "owner"})

    {:ok, current}
  end

  @doc "Makes the account due at the next scheduler run (\"fetch now\")."
  def make_due(account), do: update(account, %{next_check_at: nil})

  def update(account, attrs) do
    account
    |> Account.update_changeset(attrs)
    |> repo().update()
    |> tap_ok(&Events.account_changed/1)
  end

  # ── the schedule ─────────────────────────────────────────────────────

  @doc """
  After a good visit: due again after one interval (a private account,
  whose posts can't be read, after `private_recheck_days`), failures cleared.
  """
  def record_success(account, attrs) do
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    hours =
      if attrs[:is_private],
        do: Config.private_recheck_days() * 24,
        else: interval_for(account)

    update(
      account,
      Map.merge(attrs, %{
        status: if(account.status == "paused", do: "paused", else: "active"),
        failure_count: 0,
        last_error: nil,
        last_checked_at: now,
        last_success_at: now,
        next_check_at: DateTime.add(now, hours * 3600)
      })
    )
  end

  @doc """
  Notes the day's follower, following and post counts (one row a day, the
  last visit of the day wins). Nothing is written when the provider gave none.
  """
  def record_stats(account, profile) do
    counts = Map.take(profile, [:follower_count, :following_count, :posts_count])

    if Enum.any?(counts, fn {_, v} -> is_integer(v) end) do
      repo().insert_all(
        AccountStat,
        [Map.merge(counts, %{account_uuid: account.uuid, on: Date.utc_today()})],
        on_conflict: {:replace, [:follower_count, :following_count, :posts_count]},
        conflict_target: [:account_uuid, :on]
      )
    end

    :ok
  end

  @doc "`[{date, follower_count}]` for the last `days` days, oldest first."
  def follower_history(account_uuid, days \\ 90) do
    since = Date.add(Date.utc_today(), -days)

    from(s in AccountStat,
      where: s.account_uuid == ^account_uuid and s.on >= ^since,
      order_by: s.on,
      select: {s.on, s.follower_count}
    )
    |> repo().all()
  end

  @doc """
  After a failed visit: backs this account off; three in a row mark it
  failing. "Not found" twice in a row marks it gone (renamed or deleted on
  Instagram): it is not visited again until staff resume it.
  """
  def record_failure(account, error) do
    now = DateTime.utc_now() |> DateTime.truncate(:second)
    failures = account.failure_count + 1
    error_text = error |> inspect() |> String.slice(0, 500)
    gone? = error == :not_found and account.last_error == inspect(:not_found)

    status =
      cond do
        account.status == "paused" -> "paused"
        gone? -> "gone"
        failures >= 3 -> "failing"
        true -> account.status
      end

    result =
      update(account, %{
        status: status,
        failure_count: failures,
        last_error: error_text,
        last_checked_at: now,
        next_check_at:
          if(status == "gone",
            do: nil,
            else: DateTime.add(now, backoff_hours(failures, account) * 3600)
          )
      })

    if status in ["failing", "gone"] and status != account.status,
      do: Alerts.accounts_in_trouble(counts())

    result
  end

  @doc """
  A visit that could not happen for a reason that is not this account's
  fault (the crawler was held): try again when the hold ends.
  """
  def postpone(account, until), do: update(account, %{next_check_at: until})

  @doc false
  def backoff_hours(failures, account \\ nil),
    do: interval_for(account) * Integer.pow(2, min(failures - 1, 4))

  @doc "Recounts an account's stored media."
  def refresh_media_count(account) do
    n = repo().aggregate(from(m in Media, where: m.account_uuid == ^account.uuid), :count)
    update(account, %{media_count: n})
  end

  @doc "An account's stored media, newest first, with its post: `%{entries, page, pages, total}`."
  def media(account_uuid, page \\ 1, per_page \\ 48) do
    base = from(m in Media, where: m.account_uuid == ^account_uuid)
    total = repo().aggregate(base, :count)

    entries =
      from(m in base,
        order_by: [desc_nulls_last: m.taken_at, asc: m.position],
        limit: ^per_page,
        offset: ^((max(page, 1) - 1) * per_page),
        preload: [:post]
      )
      |> repo().all()

    %{
      entries: entries,
      page: max(page, 1),
      total: total,
      pages: max(div(total + per_page - 1, per_page), 1)
    }
  end

  # ── the fetch log ────────────────────────────────────────────────────

  def recent_fetches(account_uuid, limit \\ 20) do
    from(f in Fetch,
      where: f.account_uuid == ^account_uuid,
      order_by: [desc: f.started_at],
      limit: ^limit
    )
    |> repo().all()
  end

  @doc "API calls made since midnight UTC."
  def calls_today do
    midnight = DateTime.new!(Date.utc_today(), ~T[00:00:00], "Etc/UTC")
    repo().aggregate(from(f in Fetch, where: f.started_at >= ^midnight), :sum, :api_calls) || 0
  end

  @doc "Per day for the last `days` days: visits, failures, new posts, new media, calls."
  def daily_stats(days \\ 30) do
    since = Date.add(Date.utc_today(), -(days - 1))
    since_dt = DateTime.new!(since, ~T[00:00:00], "Etc/UTC")

    rows =
      from(f in Fetch,
        where: f.started_at >= ^since_dt,
        group_by: fragment("(?)::date", f.started_at),
        select:
          {fragment("(?)::date", f.started_at),
           %{
             visits: count(f.uuid),
             failures: filter(count(f.uuid), f.result == "error"),
             new_posts: sum(f.new_posts),
             new_media: sum(f.new_media),
             calls: sum(f.api_calls)
           }}
      )
      |> repo().all()
      |> Map.new()

    for d <- Date.range(since, Date.utc_today()) do
      Map.merge(
        %{date: d, visits: 0, failures: 0, new_posts: 0, new_media: 0, calls: 0},
        rows[d] || %{}
      )
      |> Map.update!(:new_posts, &(&1 || 0))
      |> Map.update!(:new_media, &(&1 || 0))
      |> Map.update!(:calls, &(&1 || 0))
    end
  end

  def log_fetch(attrs) do
    struct(Fetch, attrs) |> repo().insert()
  end

  @doc "Deletes fetch log rows older than `days` days. Answers how many went."
  def prune_fetches(days) do
    since = DateTime.add(DateTime.utc_now(), -days * 86_400)
    {n, _} = repo().delete_all(from(f in Fetch, where: f.started_at < ^since))
    n
  end

  # ── helpers ──────────────────────────────────────────────────────────

  defp log(action, account, actor_uuid) do
    PhoenixKit.Activity.log(@module, action,
      actor_uuid: actor_uuid,
      resource_type: "instagram_account",
      resource_uuid: account.uuid,
      metadata: %{"name" => "@" <> account.username}
    )
  end

  defp tap_ok({:ok, value} = ok, fun) do
    fun.(value)
    ok
  end

  defp tap_ok(other, _fun), do: other
end
