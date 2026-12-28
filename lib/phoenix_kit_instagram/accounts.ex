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
    page = page_number(params["page"])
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

  defp page_number(p) do
    case Integer.parse(to_string(p || "1")) do
      {n, _} when n > 0 -> min(n, 100_000)
      _ -> 1
    end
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

  # By the part before ":" (owner refs are "kind:id"), compared as text.
  defp filter_owner(query, kind),
    do: from(a in query, where: fragment("split_part(?, ':', 1)", a.owner_ref) == ^kind)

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
    [d1, d2, d3] = for d <- [1, 2, 3], do: DateTime.add(now, -d * 86_400)

    {a, b, c} =
      from(a in Account,
        where: a.status == "active",
        select:
          {filter(count(a.uuid), is_nil(a.last_success_at) or a.last_success_at < ^d1),
           filter(count(a.uuid), is_nil(a.last_success_at) or a.last_success_at < ^d2),
           filter(count(a.uuid), is_nil(a.last_success_at) or a.last_success_at < ^d3)}
      )
      |> repo().one()

    %{1 => a, 2 => b, 3 => c}
  end

  def private_count,
    do: repo().aggregate(from(a in Account, where: a.is_private), :count)

  @doc "How many accounts are due for a visit now."
  def due_count do
    now = DateTime.utc_now()

    repo().aggregate(
      from(a in Account,
        where: a.status in ["active", "failing"],
        where: is_nil(a.next_check_at) or a.next_check_at <= ^now
      ),
      :count
    )
  end

  @doc """
  Marks accounts as taken by a queued visit: not due again for `minutes`
  (the visit sets the real next time). A visit that dies without a word (a
  job timeout) is retried after that, and the scheduler doesn't pick
  accounts already queued.
  """
  def lease(uuids, minutes \\ 60) do
    now = DateTime.utc_now()
    until = now |> DateTime.add(minutes * 60) |> DateTime.truncate(:second)

    # Only accounts still due: one whose visit already finished keeps the
    # time that visit set.
    repo().update_all(
      from(a in Account,
        where: a.uuid in ^uuids,
        where: is_nil(a.next_check_at) or a.next_check_at <= ^now
      ),
      set: [next_check_at: until]
    )
  end

  @doc "Keeps the places where unfinished walks stopped (see `Crawler`)."
  def save_cursors(account, cursors) do
    repo().update_all(from(a in Account, where: a.uuid == ^account.uuid),
      set: [backfill_cursors: cursors]
    )
  end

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
        |> case do
          # Followed by someone else a moment ago: that row.
          {:error, %Ecto.Changeset{errors: [username: {_, [{:constraint, :unique} | _]}]}} = err ->
            case get_by_username(username) do
              %Account{} = account -> maybe_set_owner(account, opts[:owner_ref])
              nil -> err
            end

          other ->
            other
        end
    end
  end

  defp maybe_set_owner(account, owner) when owner in [nil, ""], do: {:ok, account}
  defp maybe_set_owner(%Account{owner_ref: owner} = account, owner), do: {:ok, account}

  # Claimed only while nobody owns it (two owners claiming at once: one
  # wins, the other gets the conflict).
  defp maybe_set_owner(account, owner) do
    {n, _} =
      repo().update_all(
        from(a in Account, where: a.uuid == ^account.uuid and is_nil(a.owner_ref)),
        set: [owner_ref: owner, updated_at: DateTime.utc_now() |> DateTime.truncate(:second)]
      )

    case get(account.uuid) do
      %Account{owner_ref: ^owner} = account ->
        if n > 0, do: Events.account_changed(account)
        {:ok, account}

      %Account{owner_ref: other} ->
        {:error, {:owner_conflict, other}}

      nil ->
        {:error, :account_gone}
    end
  end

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
    attrs = Map.new(attrs, fn {k, v} -> {to_string(k), v} end)

    with {:ok, changes} <- option_changes(attrs),
         {:ok, a} <- update(account, changes) do
      log("instagram.account_options", a, actor_uuid)
      {:ok, a}
    end
  end

  # Only the options present are changed.
  defp option_changes(attrs) do
    Enum.reduce_while(attrs, {:ok, %{}}, fn
      {"kinds", v}, {:ok, acc} ->
        case kinds_value(v) do
          # An own choice of nothing would store nothing: pause it instead.
          "" -> {:halt, {:error, :no_kinds}}
          k -> {:cont, {:ok, Map.put(acc, :kinds, k)}}
        end

      {"interval_hours", v}, {:ok, acc} ->
        case interval_value(v) do
          {:ok, h} -> {:cont, {:ok, Map.put(acc, :interval_hours, h)}}
          :error -> {:halt, {:error, :invalid_interval}}
        end

      {"store_files", v}, {:ok, acc} ->
        {:cont, {:ok, Map.put(acc, :store_files, v not in [false, "false", "0", nil])}}

      _, acc ->
        {:cont, acc}
    end)
  end

  # nil or "" = the module setting; a list (even empty) = this account's own.
  defp kinds_value(v) when v in [nil, ""], do: nil

  defp kinds_value(list) when is_list(list),
    do: list |> Enum.filter(&(&1 in ~w(photo video carousel))) |> Enum.join(",")

  defp kinds_value(s) when is_binary(s), do: kinds_value(String.split(s, ",", trim: true))

  defp interval_value(v) when v in [nil, ""], do: {:ok, nil}
  defp interval_value(v) when is_integer(v), do: {:ok, v |> max(1) |> min(24 * 30)}

  defp interval_value(v) do
    case Integer.parse(to_string(v)) do
      {n, ""} -> interval_value(n)
      _ -> :error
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
      stays paused, a gone one stays gone). The owner's other running
      accounts are paused: an old handle keeps its stored media but is no
      longer visited.
    * `sync_owner("artist:…", nil)` — the owner is gone or unpublished: all
      its running accounts are paused, nothing is deleted.

  Answers `{:ok, account | nil}`, or changes nothing and answers
  `{:error, :invalid_handle}` for something that is not a username or
  profile link, or `{:error, {:owner_conflict, other_ref}}` when the handle
  is already followed for another owner (one Instagram account has one
  owner).
  """
  def sync_owner(owner_ref, handle) when is_binary(owner_ref) do
    handle = if is_binary(handle), do: String.trim(handle), else: handle

    cond do
      handle in [nil, ""] ->
        pause_owned(owner_ref, nil)
        {:ok, nil}

      not is_binary(handle) or not Account.valid_username?(handle) ->
        {:error, :invalid_handle}

      true ->
        case get_by_username(handle) do
          %Account{owner_ref: other} when other not in [nil, "", owner_ref] ->
            {:error, {:owner_conflict, other}}

          nil ->
            # Instagram renamed the owner's account: the host still has the
            # old name. Keep following the account by its new name.
            case renamed_from(owner_ref, handle) do
              %Account{} = account ->
                with {:ok, account} <- resume_owned(account) do
                  pause_owned(owner_ref, account.uuid)
                  {:ok, account}
                end

              nil ->
                follow_for(owner_ref, handle)
            end

          _ ->
            follow_for(owner_ref, handle)
        end
    end
  end

  defp follow_for(owner_ref, handle) do
    with {:ok, account} <- track(handle, owner_ref: owner_ref),
         {:ok, account} <- resume_owned(account) do
      pause_owned(owner_ref, account.uuid)
      {:ok, account}
    end
  end

  defp renamed_from(owner_ref, handle) do
    norm = Account.normalize_username(handle)

    repo().one(
      from(a in Account,
        where: a.owner_ref == ^owner_ref and ^norm in a.former_usernames,
        order_by: [desc: a.updated_at],
        limit: 1
      )
    )
  end

  defp resume_owned(%Account{status: "paused", paused_by: "owner"} = a),
    do: update(a, %{status: "active", paused_by: nil, next_check_at: nil, hidden: false})

  defp resume_owned(%Account{hidden: true} = a), do: update(a, %{hidden: false})
  defp resume_owned(a), do: {:ok, a}

  # The owner's other accounts are hidden from the feed (whatever their
  # state), and the running ones paused. Staff-paused and gone accounts keep
  # their state.
  defp pause_owned(owner_ref, keep_uuid) do
    for a <- by_owner(owner_ref), a.uuid != keep_uuid do
      if a.status in ["active", "failing"],
        do: update(a, %{status: "paused", paused_by: "owner", hidden: true}),
        else: if(!a.hidden, do: update(a, %{hidden: true}))
    end
  end

  @doc """
  Makes the account due at the next scheduler run ("fetch now"). Answers
  `{:ok, account}`, or `{:error, :account_gone}` when it was removed.
  """
  def make_due(account) do
    repo().update_all(from(a in Account, where: a.uuid == ^account.uuid),
      set: [next_check_at: nil]
    )

    case get(account.uuid) do
      nil ->
        {:error, :account_gone}

      account ->
        Events.account_changed(account)
        {:ok, account}
    end
  end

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
    # The row as it is now: a pause made while the visit ran must stand.
    # Removed meanwhile: nothing to record.
    with %Account{} = account <- get(account.uuid) || {:error, :account_gone} do
      hours =
        if attrs[:is_private],
          do: Config.private_recheck_days() * 24,
          else: interval_for(account)

      # A pause or removal made by staff while this runs is not overwritten.
      set_status_unless_stopped(account, "active")

      update(
        account,
        Map.merge(attrs, %{
          failure_count: 0,
          last_error: nil,
          last_checked_at: now,
          last_success_at: now,
          next_check_at: DateTime.add(now, hours * 3600)
        })
      )
    end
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
        # A count the provider left out keeps the one already noted today.
        on_conflict:
          from(s in AccountStat,
            update: [
              set: [
                follower_count:
                  fragment("COALESCE(EXCLUDED.follower_count, ?)", s.follower_count),
                following_count:
                  fragment("COALESCE(EXCLUDED.following_count, ?)", s.following_count),
                posts_count: fragment("COALESCE(EXCLUDED.posts_count, ?)", s.posts_count)
              ]
            ]
          ),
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

    with %Account{} = account <- get(account.uuid) || {:error, :account_gone} do
      failures = account.failure_count + 1
      error_text = error |> inspect() |> String.slice(0, 500)
      gone? = error == :not_found and account.last_error == inspect(:not_found)

      status =
        cond do
          account.status in ["paused", "gone"] -> account.status
          gone? -> "gone"
          failures >= 3 -> "failing"
          true -> account.status
        end

      if status != account.status, do: set_status_unless_stopped(account, status)

      result =
        update(account, %{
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
  end

  defp set_status_unless_stopped(account, status) do
    repo().update_all(
      from(a in Account, where: a.uuid == ^account.uuid and a.status not in ["paused", "gone"]),
      set: [status: status]
    )
  end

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
