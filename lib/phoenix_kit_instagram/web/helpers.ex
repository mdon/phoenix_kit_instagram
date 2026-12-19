defmodule PhoenixKitInstagram.Web.Helpers do
  @moduledoc false
  use Phoenix.Component

  alias PhoenixKit.Users.Auth.Scope
  alias PhoenixKit.Utils.Routes

  def manage?(socket_or_assigns) do
    scope =
      case socket_or_assigns do
        %Phoenix.LiveView.Socket{assigns: a} -> a[:phoenix_kit_current_scope]
        a -> a[:phoenix_kit_current_scope]
      end

    Scope.can?(scope, "instagram.manage")
  end

  def accounts_path(params \\ %{}) do
    query = URI.encode_query(params)
    Routes.path(if(query == "", do: "/admin/instagram", else: "/admin/instagram?" <> query))
  end

  def account_path(account), do: Routes.path("/admin/instagram/accounts/#{account.uuid}")

  def status_label("active"), do: "Active"
  def status_label("paused"), do: "Paused"
  def status_label("failing"), do: "Failing"
  def status_label("gone"), do: "Gone"
  def status_label(other), do: other

  attr(:ref, :string, default: nil)
  attr(:owners, :map, default: %{})

  @doc "An account's owner: the host's name and link for it, or the raw reference."
  def owner(assigns) do
    ~H"""
    <%= case Map.get(@owners, @ref) do %>
      <% {label, path} when is_binary(path) -> %>
        <.link navigate={path} class="link link-hover">{label}</.link>
      <% {label, _} -> %>
        {label}
      <% _ -> %>
        {@ref || "—"}
    <% end %>
    """
  end

  attr(:status, :string, required: true)

  def ig_status_badge(assigns) do
    ~H"""
    <span class={[
      "badge badge-sm",
      @status == "active" && "badge-success",
      @status == "paused" && "badge-ghost",
      @status == "failing" && "badge-error",
      @status == "gone" && "badge-warning"
    ]}>
      {status_label(@status)}
    </span>
    """
  end

  @doc "\"3 h ago\", \"in 5 h\"; nil as a dash."
  def relative(nil), do: "—"

  def relative(%DateTime{} = dt) do
    diff = DateTime.diff(dt, DateTime.utc_now())
    abs = abs(diff)

    text =
      cond do
        abs < 60 -> "#{abs} s"
        abs < 3600 -> "#{div(abs, 60)} min"
        abs < 172_800 -> "#{div(abs, 3600)} h"
        true -> "#{div(abs, 86_400)} d"
      end

    if diff < 0, do: text <> " ago", else: "in " <> text
  end

  def error_text(:no_connection), do: "No RapidAPI connection is chosen (Settings → Instagram)."
  def error_text(:daily_budget_spent), do: "Today's API call budget is spent."
  def error_text({:not_followed, name}), do: "@#{name} is not followed. Add the account first."
  def error_text(:unauthorized), do: "The API key was refused."
  def error_text(:rate_limited), do: "The API is rate-limiting; try again later."
  def error_text(:held), do: "The crawler is paused for now (see Status); try again later."
  def error_text(:not_found), do: "Instagram says this account or post doesn't exist."
  def error_text(other), do: "Failed: #{inspect(other)}"

  @doc "12,345 → \"12.3k\"; nil → \"—\"."
  def compact(nil), do: "—"
  def compact(n) when n >= 1_000_000, do: "#{Float.round(n / 1_000_000, 1)}M"
  def compact(n) when n >= 10_000, do: "#{round(n / 1000)}k"
  def compact(n) when n >= 1000, do: "#{Float.round(n / 1000, 1)}k"
  def compact(n), do: to_string(n)
end
