defmodule PhoenixKitInstagram.Workers.Pruner do
  @moduledoc """
  Runs once a day (`PhoenixKitInstagram.oban_crons/0`): deletes fetch log
  rows older than `log_days` (90 by default). The daily follower numbers are
  kept; they are one small row per account a day.
  """
  use Oban.Worker, queue: :instagram, max_attempts: 3

  alias PhoenixKitInstagram.{Accounts, Config}

  @impl Oban.Worker
  def perform(_job), do: {:ok, Accounts.prune_fetches(Config.log_days())}
end
