defmodule PhoenixKitInstagram.Workers.Scheduler do
  @moduledoc """
  Runs from cron every 5 minutes (`PhoenixKitInstagram.oban_crons/0`) and
  queues a visit for the accounts that are due, `accounts_per_run` at a time
  (10, as production). Does nothing while the module or the crawler is off,
  while no connection is set, while the crawler is held (key refused, rate
  limit), or once the day's call budget is spent.
  """
  use Oban.Worker, queue: :instagram, max_attempts: 1

  alias PhoenixKitInstagram.{Accounts, Config, Connection, Hold}
  alias PhoenixKitInstagram.Workers.Visit

  @impl Oban.Worker
  def perform(_job) do
    cond do
      not Config.enabled?() -> {:ok, :module_off}
      not Config.fetch_enabled?() -> {:ok, :crawler_off}
      match?({:error, _}, Connection.fetch()) -> {:ok, :no_connection}
      Hold.held?() -> {:ok, :held}
      budget_spent?() -> {:ok, :budget_spent}
      true -> {:ok, queue(Accounts.due(per_run()))}
    end
  end

  @doc """
  How many accounts one run queues: the `accounts_per_run` setting, or more
  when more are due than that clears within an hour (12 runs), so a large
  list or a backlog after an outage is not left behind. At most 200.
  """
  def per_run do
    setting = Config.accounts_per_run()
    min(max(setting, div(Accounts.due_count() + 11, 12)), max(setting, 200))
  end

  @doc """
  Queues a visit for each account, and leases them so the next runs don't
  pick them again while they wait. Answers how many were queued.
  """
  def queue(accounts) do
    # Leased before the jobs exist, so a visit that finishes quickly sets
    # its own next time after the lease, not before it.
    Accounts.lease(Enum.map(accounts, & &1.uuid))

    queued = Enum.map(accounts, fn a -> {a, a.uuid |> Visit.new_for() |> Oban.insert()} end)

    # Not queued after all: due again at the next run.
    for {a, {:error, _}} <- queued, do: Accounts.make_due(a)

    Enum.count(queued, &match?({_, {:ok, %{conflict?: false}}}, &1))
  end

  defp budget_spent? do
    budget = Config.daily_call_budget()
    budget > 0 and Accounts.calls_today() >= budget
  end
end
