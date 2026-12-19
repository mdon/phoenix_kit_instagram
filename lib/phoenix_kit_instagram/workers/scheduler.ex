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
      true -> {:ok, queue(Accounts.due(Config.accounts_per_run()))}
    end
  end

  @doc "Queues a visit for each account; answers how many were queued."
  def queue(accounts) do
    accounts
    |> Enum.map(fn a -> a.uuid |> Visit.new_for() |> Oban.insert() end)
    |> Enum.count(&match?({:ok, %{conflict?: false}}, &1))
  end

  defp budget_spent? do
    budget = Config.daily_call_budget()
    budget > 0 and Accounts.calls_today() >= budget
  end
end
