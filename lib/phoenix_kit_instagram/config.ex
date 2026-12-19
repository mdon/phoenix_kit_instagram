defmodule PhoenixKitInstagram.Config do
  @moduledoc """
  The module's settings, stored in PhoenixKit's settings table. Defaults
  follow how theagents.club's production crawler runs (10 accounts a run, each
  account once a day, photos, videos and carousels), plus the fixes this
  module adds (paging back to a known post, per-account back-off, a call budget).
  """

  alias PhoenixKit.Settings

  @module_key "instagram"

  @defaults %{
    "instagram_fetch_enabled" => "true",
    "instagram_connection_uuid" => "",
    "instagram_accounts_per_run" => "10",
    "instagram_check_interval_hours" => "24",
    "instagram_max_pages" => "3",
    "instagram_daily_call_budget" => "0",
    "instagram_fetch_kinds" => "photo,video,carousel",
    "instagram_uploader_uuid" => "",
    "instagram_max_video_mb" => "300",
    "instagram_private_recheck_days" => "7",
    "instagram_log_days" => "90"
  }

  @doc "Every setting this module keeps, with its default."
  def defaults, do: @defaults

  def module_key, do: @module_key

  @doc "Whether the module is on (the Modules page switch)."
  def enabled?, do: Settings.get_boolean_setting("instagram_enabled", false)

  @doc "Whether the crawler runs. Staff switch it off and on from the Status page."
  def fetch_enabled?, do: get("instagram_fetch_enabled") == "true"

  def connection_uuid, do: blank_to_nil(get("instagram_connection_uuid"))
  def accounts_per_run, do: int("instagram_accounts_per_run", 1, 500)
  def check_interval_hours, do: int("instagram_check_interval_hours", 1, 24 * 30)
  def max_pages, do: int("instagram_max_pages", 1, 50)

  @doc "API calls allowed per UTC day; 0 means no limit."
  def daily_call_budget, do: int("instagram_daily_call_budget", 0, 10_000_000)

  @doc "Days between visits to a private account (its posts can't be read)."
  def private_recheck_days, do: int("instagram_private_recheck_days", 1, 365)

  @doc "Days the fetch log is kept."
  def log_days, do: int("instagram_log_days", 7, 3650)

  def max_video_bytes, do: int("instagram_max_video_mb", 1, 4096) * 1_000_000

  @doc "Which kinds of post are stored: any of `photo`, `video`, `carousel`."
  def fetch_kinds do
    get("instagram_fetch_kinds")
    |> String.split(",", trim: true)
    |> Enum.map(&String.trim/1)
    |> Enum.filter(&(&1 in ~w(photo video carousel)))
  end

  @doc """
  The user stored files are attributed to: the setting, else the first Owner.
  PhoenixKit storage needs an uploader for every file.
  """
  def uploader_uuid do
    case blank_to_nil(get("instagram_uploader_uuid")) do
      nil ->
        case PhoenixKit.Users.Roles.users_with_role("Owner") do
          [user | _] -> user.uuid
          _ -> nil
        end

      uuid ->
        uuid
    end
  end

  def get(key),
    do: Settings.get_setting(key, Map.fetch!(@defaults, key)) || Map.fetch!(@defaults, key)

  @doc """
  Names for owner references, from the host's resolver if it set one:

      config :phoenix_kit_instagram, owner_resolver: {MyApp.Instagram, :owners}

  The function gets a list of owner_ref strings and answers a map of
  owner_ref => {label, path_or_nil}. Without one, the reference itself shows.
  """
  def owner_labels(refs) do
    refs = refs |> Enum.reject(&(&1 in [nil, ""])) |> Enum.uniq()

    with [_ | _] <- refs,
         {mod, fun} <- Application.get_env(:phoenix_kit_instagram, :owner_resolver) do
      apply(mod, fun, [refs])
    else
      _ -> %{}
    end
  rescue
    _ -> %{}
  end

  @doc "The provider module set in config instead of the RapidAPI adapter, if any."
  def provider_override, do: Application.get_env(:phoenix_kit_instagram, :provider)

  @doc "Saves the given settings (only keys this module owns)."
  def save(params, actor_uuid) do
    params
    |> Map.take(Map.keys(@defaults))
    |> Enum.each(fn {key, value} ->
      Settings.update_setting(key, to_string(value), actor_uuid: actor_uuid)
    end)

    :ok
  end

  defp int(key, min, max) do
    case Integer.parse(to_string(get(key))) do
      {n, _} -> n |> max(min) |> min(max)
      :error -> String.to_integer(Map.fetch!(@defaults, key))
    end
  end

  defp blank_to_nil(v) when v in [nil, ""], do: nil
  defp blank_to_nil(v), do: v
end
