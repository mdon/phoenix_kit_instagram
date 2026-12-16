defmodule PhoenixKitInstagram.Workers.Visit do
  @moduledoc """
  Visits one account (`PhoenixKitInstagram.Crawler.visit/1`). Unique per
  account while queued or running, so the scheduler and "fetch now" never
  visit the same account twice at once. Not retried: a failure backs the
  account off and the schedule brings it round again.
  """
  use Oban.Worker,
    queue: :instagram,
    max_attempts: 1,
    unique: [
      keys: [:account_uuid],
      states: [:available, :scheduled, :executing, :retryable],
      period: :infinity
    ]

  alias PhoenixKitInstagram.{Accounts, Crawler}

  def new_for(account_uuid), do: new(%{"account_uuid" => to_string(account_uuid)})

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"account_uuid" => uuid}}) do
    case Accounts.get(uuid) do
      nil -> {:cancel, :account_gone}
      %{status: "paused"} -> {:cancel, :paused}
      account -> account |> Crawler.visit() |> result()
    end
  end

  defp result({:ok, summary}), do: {:ok, summary}
  # Recorded on the account already; the job itself is done.
  defp result({:error, reason}), do: {:cancel, reason}

  @impl Oban.Worker
  def timeout(_job), do: :timer.minutes(30)
end
