defmodule PhoenixKitInstagram.Web.StatusLive do
  @moduledoc """
  How the crawler is doing: the on/off switch, today's numbers, accounts by
  status and the last 30 days. Production's "Crawler" page, without its
  global circuit breaker (accounts back off one by one here).
  """
  use PhoenixKitWeb, :live_view

  import PhoenixKitInstagram.Web.Helpers

  alias PhoenixKitInstagram.{Accounts, Config, Connection, Events, Hold, Quota}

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
      due: Accounts.due_count(),
      budget: Config.daily_call_budget(),
      calls_today: Accounts.calls_today(),
      hold: Hold.current(),
      quota: Quota.get(),
      owner_counts: Accounts.counts_by_owner(),
      stale: Accounts.stale_counts(),
      private: Accounts.private_count()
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

  def handle_event("lift_hold", _, socket) do
    if manage?(socket) do
      Hold.lift()

      PhoenixKit.Activity.log("instagram", "instagram.hold_lifted",
        actor_uuid: PhoenixKitWeb.Actor.uuid(socket)
      )

      {:noreply, socket |> put_flash(:info, "The crawler goes on at its next run.") |> load()}
    else
      {:noreply, socket}
    end
  end

  @impl true
  def handle_info(:tick, socket), do: {:noreply, load(socket)}
  def handle_info({:instagram_account_changed, _}, socket), do: {:noreply, socket}
  def handle_info(_, socket), do: {:noreply, socket}

  defp hold_reason("unauthorized"), do: "the API key was refused"
  defp hold_reason("rate_limited"), do: "the API's rate limit or quota was reached"
  defp hold_reason(other), do: other

  defp owner_label("none"), do: "No owner"
  defp owner_label(kind), do: String.capitalize(kind)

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
        <div :if={@hold} class="alert alert-warning mt-3">
          <.icon name="hero-pause-circle" class="w-5 h-5" />
          <span>
            Paused until {Calendar.strftime(@hold.until, "%d %b %H:%M")} UTC: {hold_reason(@hold.reason)}.
            Accounts are not counted as failing meanwhile.
          </span>
          <button :if={@manage} type="button" phx-click="lift_hold" class="btn btn-sm">Go on now</button>
        </div>
        <p class="text-sm text-base-content/60 mt-2">
          Every 5 minutes the next {Config.accounts_per_run()} due accounts (more when many are due) are visited; each account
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
          <div class="stat-desc">
            {if @budget > 0, do: "of #{@budget} allowed", else: "no daily limit"}
            <span :if={@quota} class="block">
              Plan: {@quota.remaining}{if @quota.limit, do: " of #{@quota.limit}"} left
            </span>
          </div>
        </div>
        <div class="stat">
          <div class="stat-title">Due now</div>
          <div class="stat-value text-2xl">{@due}</div>
          <div class="stat-desc">
            {Enum.map_join(PhoenixKitInstagram.Schemas.Account.statuses(), " · ", fn s -> "#{Map.get(@counts, s, 0)} #{String.downcase(status_label(s))}" end)}
          </div>
        </div>
      </div>

      <.form_section title="Accounts" icon="hero-user-group">
        <div class="grid gap-6 sm:grid-cols-3 text-sm">
          <div>
            <div class="font-medium mb-1">By status</div>
            <ul class="space-y-0.5">
              <li :for={s <- PhoenixKitInstagram.Schemas.Account.statuses()}>
                <.link navigate={accounts_path(%{"status" => s})} class="link link-hover">
                  {status_label(s)}
                </.link>
                <span class="text-base-content/60">{Map.get(@counts, s, 0)}</span>
              </li>
              <li>
                <.link navigate={accounts_path(%{"private" => "1"})} class="link link-hover">Private</.link>
                <span class="text-base-content/60">{@private}</span>
              </li>
            </ul>
          </div>
          <div>
            <div class="font-medium mb-1">By owner</div>
            <ul class="space-y-0.5">
              <li :for={{kind, n} <- Enum.sort(@owner_counts)}>
                <.link navigate={accounts_path(%{"owner" => kind})} class="link link-hover">
                  {owner_label(kind)}
                </.link>
                <span class="text-base-content/60">{n}</span>
              </li>
            </ul>
          </div>
          <div>
            <div class="font-medium mb-1">Active, no good visit for</div>
            <ul class="space-y-0.5">
              <li :for={d <- [1, 2, 3]}>
                <.link navigate={accounts_path(%{"stale" => to_string(d)})} class="link link-hover">
                  {d}+ day{if d > 1, do: "s"}
                </.link>
                <span class={["text-base-content/60", @stale[d] > 0 && d >= 2 && "text-warning"]}>{@stale[d]}</span>
              </li>
            </ul>
          </div>
        </div>
      </.form_section>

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
