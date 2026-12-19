defmodule PhoenixKitInstagram.Alerts do
  @moduledoc """
  In-app notifications (the bell) for the people who look after the crawler:
  every Owner and Admin. Each alert has a fixed key, so a repeat refreshes the
  one entry instead of piling up ("4 Instagram accounts failing").

  Never raises: an alert that cannot be posted is logged and dropped.
  """
  require Logger

  alias PhoenixKit.Notifications
  alias PhoenixKit.Utils.Routes

  def held(reason, until) do
    text =
      case reason do
        :unauthorized ->
          "Instagram crawler paused: the API key was refused. Check Settings → Instagram."

        :rate_limited ->
          "Instagram crawler paused until #{Calendar.strftime(until, "%H:%M")} UTC: the API's rate limit or quota was reached."

        other ->
          "Instagram crawler paused: #{inspect(other)}."
      end

    post("instagram:held", text, "/admin/instagram/status")
  end

  @doc "Called when an account turns failing or gone; the text counts them all."
  def accounts_in_trouble(counts) do
    failing = Map.get(counts, "failing", 0)
    gone = Map.get(counts, "gone", 0)

    if failing + gone > 0 do
      parts =
        [failing > 0 && "#{failing} failing", gone > 0 && "#{gone} gone"]
        |> Enum.filter(& &1)
        |> Enum.join(", ")

      post("instagram:accounts", "Instagram accounts need a look: #{parts}.", "/admin/instagram")
    end
  end

  def budget_spent(budget),
    do:
      post(
        "instagram:budget",
        "Instagram crawler reached today's limit of #{budget} API calls; it goes on tomorrow.",
        "/admin/instagram/status"
      )

  @doc "Nothing to clear in the bell (alerts age out); kept for symmetry."
  def clear(_key), do: :ok

  defp post(key, text, path) do
    if Code.ensure_loaded?(Notifications) and function_exported?(Notifications, :upsert_inapp, 3) do
      for uuid <- recipients() do
        Notifications.upsert_inapp(uuid, key, %{
          text: text,
          icon: "hero-camera",
          link: Routes.path(path)
        })
      end
    end

    :ok
  rescue
    e ->
      Logger.warning("[instagram] alert #{key} not posted: #{Exception.message(e)}")
      :ok
  end

  defp recipients do
    for role <- ["Owner", "Admin"],
        user <- PhoenixKit.Users.Roles.users_with_role(role),
        uniq: true,
        do: user.uuid
  end
end
