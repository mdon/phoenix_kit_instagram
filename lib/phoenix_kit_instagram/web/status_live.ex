defmodule PhoenixKitInstagram.Web.StatusLive do
  @moduledoc """
  How the crawler is doing: the on/off switch, today's numbers, accounts by
  status and the last 30 days. Production's "Crawler" page, without its
  global circuit breaker (accounts back off one by one here).
  """
  use PhoenixKitWeb, :live_view

  import PhoenixKitInstagram.Web.Helpers

  alias PhoenixKitInstagram.{Accounts, Config, Connection, Events}

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket) do
      Events.subscribe()
      :timer.send_interval(60_000, :tick)
    end

    {:ok, socket |> assign(page_title: "Status") |> load()}
  end

  defp load(socket) do
    days = Accounts.daily_stats(30)
    today = List.last(days)

    assign(socket,
      fetch_enabled: Config.fetch_enabled?(),
      connected: match?({:ok, _, _}, Connection.fetch()),
      counts: Accounts.counts(),
      days: days,
      today: today,
      due: length(Accounts.due(10_000)),
      budget: Config.daily_call_budget(),
      calls_today: Accounts.calls_today()
    )
  end

  @impl true
  def handle_event("toggle", _, socket) do
    if manage?(socket) do
      new = if socket.assigns.fetch_enabled, do: "false", else: "true"
      Config.save(%{"instagram_fetch_enabled" => new}, PhoenixKitWeb.Actor.uuid(socket))

      PhoenixKit.Activity.log(
        "instagram",
        "instagram.crawler_#{if new == "true", do: "on", else: "off"}",
        actor_uuid: PhoenixKitWeb.Actor.uuid(socket)
      )

      {:noreply, load(socket)}
    else
      {:noreply, socket}
    end
  end

  @impl true
  def handle_info(:tick, socket), do: {:noreply, load(socket)}
  def handle_info({:instagram_account_changed, _}, socket), do: {:noreply, socket}
  def handle_info(_, socket), do: {:noreply, socket}

  defp bar_height(value, days) do
    max = days |> Enum.map(& &1.new_media) |> Enum.max(fn -> 0 end)
    if max == 0, do: 0, else: round(value / max * 100)
  end

  @impl true
  def render(assigns) do
    assigns = assign(assigns, manage: manage?(assigns))

    ~H"""
    <div class="container mx-auto px-4 py-6 space-y-4">
      <.form_section title="Crawler" icon="hero-signal">
        <div class="flex flex-wrap items-center gap-4">
          <label class="flex items-center gap-3 cursor-pointer">
            <input
              type="checkbox"
              class="toggle toggle-success"
              checked={@fetch_enabled}
              disabled={not @manage}
              phx-click="toggle"
            />
            <span class="font-medium">{if @fetch_enabled, do: "Running", else: "Switched off"}</span>
          </label>
          <span :if={not @connected} class="text-sm text-warning">
            No RapidAPI connection is chosen, so nothing is fetched (Settings → Instagram).
          </span>
        </div>
        <p class="text-sm text-base-content/60 mt-2">
          Every 5 minutes the next {Config.accounts_per_run()} due accounts are visited; each account
          about every {Config.check_interval_hours()} h. A failing account waits longer each time
          and does not stop the others.
        </p>
      </.form_section>

      <div class="stats stats-vertical sm:stats-horizontal shadow w-full bg-base-100">
        <div class="stat">
          <div class="stat-title">Visits today</div>
          <div class="stat-value text-2xl">{@today.visits}</div>
          <div class="stat-desc">{@today.failures} failed</div>
        </div>
        <div class="stat">
          <div class="stat-title">New files today</div>
          <div class="stat-value text-2xl">{@today.new_media}</div>
          <div class="stat-desc">{@today.new_posts} new posts</div>
        </div>
        <div class="stat">
          <div class="stat-title">API calls today</div>
          <div class="stat-value text-2xl">{@calls_today}</div>
          <div class="stat-desc">{if @budget > 0, do: "of #{@budget} allowed", else: "no daily limit"}</div>
        </div>
        <div class="stat">
          <div class="stat-title">Due now</div>
          <div class="stat-value text-2xl">{@due}</div>
          <div class="stat-desc">
            {Enum.map_join(PhoenixKitInstagram.Schemas.Account.statuses(), " · ", fn s -> "#{Map.get(@counts, s, 0)} #{String.downcase(status_label(s))}" end)}
          </div>
        </div>
      </div>

      <.form_section title="Last 30 days: new files" icon="hero-chart-bar">
        <div class="flex items-end gap-1 h-32">
          <div
            :for={d <- @days}
            class="flex-1 bg-primary/70 rounded-t min-h-px"
            style={"height: #{bar_height(d.new_media, @days)}%"}
            title={"#{d.date}: #{d.visits} visits, #{d.failures} failed, #{d.new_media} new files, #{d.calls} calls"}
          >
          </div>
        </div>
        <div class="flex justify-between text-xs text-base-content/60 mt-1">
          <span>{List.first(@days).date}</span>
          <span>{List.last(@days).date}</span>
        </div>
      </.form_section>
    </div>
    """
  end
end
