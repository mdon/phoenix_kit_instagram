defmodule PhoenixKitInstagram.Quota do
  @moduledoc """
  What the provider last said about the plan's quota (RapidAPI sends
  `x-ratelimit-requests-remaining` / `-limit` with every answer). Kept in
  PhoenixKit settings so the Status page can show it; written at most once a
  minute.
  """
  alias PhoenixKit.Settings

  @key "instagram_quota"

  def note(remaining, limit) do
    now = System.system_time(:second)

    if now - last_write() >= 60 do
      :persistent_term.put({__MODULE__, :at}, now)

      Settings.update_setting(
        @key,
        Jason.encode!(%{remaining: remaining, limit: limit, at: now}),
        # A machine stamp: no settings-history row each minute.
        history: false
      )
    end

    :ok
  rescue
    _ -> :ok
  end

  @doc "`%{remaining, limit, at}` or nil."
  def get do
    case Settings.get_setting(@key, "") do
      "" ->
        nil

      json ->
        json
        |> Jason.decode!()
        |> then(
          &%{
            remaining: &1["remaining"],
            limit: &1["limit"],
            at: &1["at"] && DateTime.from_unix!(&1["at"])
          }
        )
    end
  rescue
    _ -> nil
  end

  defp last_write, do: :persistent_term.get({__MODULE__, :at}, 0)
end
