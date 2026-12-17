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

  alias PhoenixKitInstagram.{Config, Events, MediaStore}
  alias PhoenixKitInstagram.Schemas.{Account, Fetch, Media}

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

  @doc "A page of accounts. `params`: `q`, `status`, `page`."
  def list(params \\ %{}) do
    page = max(String.to_integer(to_string(params["page"] || "1")), 1)

    query =
      from(a in Account)
      |> filter_q(params["q"])
      |> filter_status(params["status"])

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
    with {:ok, a} <- update(account, %{status: "paused"}) do
      log("instagram.account_paused", a, actor_uuid)
      {:ok, a}
    end
  end

  @doc "Resumes a paused, failing or gone account and makes it due now."
  def resume(account, actor_uuid) do
    with {:ok, a} <-
           update(account, %{
             status: "active",
             failure_count: 0,
             last_error: nil,
             next_check_at: nil
           }) do
      log("instagram.account_resumed", a, actor_uuid)
      {:ok, a}
    end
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

  @doc "After a good visit: due again after one interval, failures cleared."
  def record_success(account, attrs) do
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    update(
      account,
      Map.merge(attrs, %{
        status: if(account.status == "paused", do: "paused", else: "active"),
        failure_count: 0,
        last_error: nil,
        last_checked_at: now,
        last_success_at: now,
        next_check_at: DateTime.add(now, Config.check_interval_hours() * 3600)
      })
    )
  end

  @doc "After a failed visit: backs this account off; three in a row mark it failing."
  def record_failure(account, error) do
    now = DateTime.utc_now() |> DateTime.truncate(:second)
    failures = account.failure_count + 1

    update(account, %{
      status:
        cond do
          account.status == "paused" -> "paused"
          failures >= 3 -> "failing"
          true -> account.status
        end,
      failure_count: failures,
      last_error: error |> inspect() |> String.slice(0, 500),
      last_checked_at: now,
      next_check_at: DateTime.add(now, backoff_hours(failures) * 3600)
    })
  end

  @doc false
  def backoff_hours(failures),
    do: Config.check_interval_hours() * Integer.pow(2, min(failures - 1, 4))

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
