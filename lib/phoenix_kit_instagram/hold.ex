defmodule PhoenixKitInstagram.Hold do
  @moduledoc """
  The crawler as a whole held back for a while, for problems that are not one
  account's fault: the API key refused (`:unauthorized`), the plan's rate
  limit or quota hit (`:rate_limited`). While held, the scheduler starts no
  visits and accounts are not marked as failing. Staff see the reason on the
  Status page and can lift it; it also lifts itself when the time is up.
  """
  alias PhoenixKit.Settings

  @until "instagram_hold_until"
  @reason "instagram_hold_reason"
  @strike "instagram_hold_strike"

  @doc "How long each kind of trouble holds the crawler."
  def duration(:unauthorized), do: 6 * 3600
  def duration(:rate_limited), do: 3600
  def duration(_), do: 3600

  @doc "Reasons that hold the crawler instead of counting against an account."
  def crawler_wide?(reason), do: reason in [:unauthorized, :rate_limited]

  @doc """
  Holds the crawler for `reason`. A hold already running that ends later is
  kept as it is (a key refused for 6 hours is not shortened by a rate limit
  met at the same time). Answers when the hold ends.
  """
  def hold(reason, account_uuid \\ nil)

  # A key refused for one account may be that account (blocked, private):
  # the crawler holds when a second account meets it within 15 minutes.
  # Two refusals in the very same instant may both note a strike and hold
  # nothing; the next refusal holds.
  def hold(:unauthorized = reason, account_uuid) when is_binary(account_uuid) do
    now = System.system_time(:second)

    with [other, at] when other != account_uuid <-
           Settings.get_setting(@strike, "") |> String.split("|"),
         {at, ""} <- Integer.parse(at),
         true <- now - at <= 900 do
      # Two different accounts (or posts) refused: the key, not them.
      Settings.update_setting(@strike, "", history: false)
      hold(reason, nil)
    else
      _ -> strike(account_uuid, now)
    end
  end

  def hold(reason, _account_uuid) do
    until = DateTime.utc_now() |> DateTime.add(duration(reason)) |> DateTime.truncate(:second)

    case current() do
      %{until: existing} = held when existing != nil ->
        if DateTime.compare(existing, until) == :lt,
          do: write(reason, until),
          else: held.until

      _ ->
        write(reason, until)
    end
  end

  defp strike(account_uuid, now) do
    Settings.update_setting(@strike, "#{account_uuid}|#{now}", history: false)
    nil
  end

  defp write(reason, until) do
    Settings.update_setting(@until, DateTime.to_iso8601(until), history: false)
    Settings.update_setting(@reason, Atom.to_string(reason), history: false)
    PhoenixKitInstagram.Alerts.held(reason, until)
    until
  end

  def lift do
    Settings.update_setting(@until, "", history: false)
    Settings.update_setting(@reason, "", history: false)
    Settings.update_setting(@strike, "", history: false)
    PhoenixKitInstagram.Alerts.clear(:held)
    :ok
  end

  @doc "`nil`, or `%{until: DateTime, reason: String}` while held."
  def current do
    with value when value not in [nil, ""] <- Settings.get_setting(@until, ""),
         {:ok, until, _} <- DateTime.from_iso8601(value),
         :gt <- DateTime.compare(until, DateTime.utc_now()) do
      %{until: until, reason: Settings.get_setting(@reason, "")}
    else
      _ -> nil
    end
  end

  def held?, do: current() != nil
end
