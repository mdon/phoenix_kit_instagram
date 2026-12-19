defmodule PhoenixKitInstagram.Web.SettingsLive do
  @moduledoc "Settings → Instagram: the connection, the pace, the budget and what is fetched."
  use PhoenixKitWeb, :live_view

  import PhoenixKitInstagram.Web.Helpers

  alias PhoenixKit.Utils.Routes
  alias PhoenixKitInstagram.{Config, Connection, MediaStore}

  @fields ~w(instagram_connection_uuid instagram_accounts_per_run instagram_check_interval_hours
             instagram_max_pages instagram_daily_call_budget instagram_max_video_mb
             instagram_private_recheck_days instagram_log_days)

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(
       page_title: "Instagram",
       page_section: "Settings",
       page_section_path: Routes.path("/admin/settings"),
       choices: Connection.choices(),
       override: PhoenixKitInstagram.Config.provider_override()
     )
     |> load()}
  end

  defp load(socket) do
    values = Map.new(@fields, &{&1, Config.get(&1)})

    assign(socket,
      values: values,
      kinds: Config.fetch_kinds(),
      saved: values,
      saved_kinds: Config.fetch_kinds()
    )
  end

  @impl true
  def handle_event("change", params, socket) do
    {:noreply,
     assign(socket,
       values: Map.merge(socket.assigns.values, Map.take(params, @fields)),
       kinds: Map.get(params, "kinds", []) |> Enum.reject(&(&1 == ""))
     )}
  end

  def handle_event("save", params, socket) do
    if manage?(socket) do
      kinds = params |> Map.get("kinds", []) |> Enum.filter(&(&1 in ~w(photo video carousel)))

      params
      |> Map.take(@fields)
      |> Map.put("instagram_fetch_kinds", Enum.join(kinds, ","))
      |> Config.save(PhoenixKitWeb.Actor.uuid(socket))

      PhoenixKit.Activity.log("instagram", "instagram.settings_changed",
        actor_uuid: PhoenixKitWeb.Actor.uuid(socket)
      )

      {:noreply, socket |> load() |> put_flash(:info, "Saved.")}
    else
      {:noreply, put_flash(socket, :error, "You may not change these settings.")}
    end
  end

  def handle_event("discard", _, socket), do: {:noreply, load(socket)}

  defp dirty?(assigns),
    do:
      assigns.values != assigns.saved or
        Enum.sort(assigns.kinds) != Enum.sort(assigns.saved_kinds)

  @impl true
  def render(assigns) do
    assigns = assign(assigns, manage: manage?(assigns), dirty: dirty?(assigns))

    ~H"""
    <div class="container mx-auto px-4 py-6 space-y-4">
      <form id="instagram-settings" phx-change="change" phx-submit="save">
        <.form_section title="Instagram" icon="hero-camera">
          <div class="space-y-5">
            <div>
              <label class="block text-sm font-medium text-base-content/70 mb-2" for="instagram-connection">
                RapidAPI connection
              </label>
              <div :if={@override} class="alert alert-info text-sm mb-2 py-2 max-w-2xl">
                <span>This site is set to use <code>{inspect(@override)}</code> instead
                (<code>config :phoenix_kit_instagram, provider:</code>), so this choice is not used.</span>
              </div>
              <select id="instagram-connection" name="instagram_connection_uuid" class="select w-full max-w-md">
                <option value="">— none: nothing is fetched —</option>
                <option
                  :for={{uuid, name} <- @choices}
                  value={uuid}
                  selected={to_string(uuid) == @values["instagram_connection_uuid"]}
                >
                  {name}
                </option>
              </select>
              <p class="text-xs text-base-content/60 mt-1">
                The key is added once under
                <.link navigate={Routes.path("/admin/settings/integrations")} class="link">Integrations</.link>
                as "RapidAPI", subscribed to Social API (social-api4).
              </p>
            </div>

            <div class="grid sm:grid-cols-2 gap-4 max-w-2xl">
              <.input
                type="number"
                name="instagram_accounts_per_run"
                id="instagram-per-run"
                value={@values["instagram_accounts_per_run"]}
                label="Accounts per run (every 5 minutes)"
              />
              <.input
                type="number"
                name="instagram_check_interval_hours"
                id="instagram-interval"
                value={@values["instagram_check_interval_hours"]}
                label="Visit each account every (hours)"
              />
              <.input
                type="number"
                name="instagram_max_pages"
                id="instagram-pages"
                value={@values["instagram_max_pages"]}
                label="Pages read per visit, at most"
              />
              <.input
                type="number"
                name="instagram_daily_call_budget"
                id="instagram-budget"
                value={@values["instagram_daily_call_budget"]}
                label="API calls per day, at most (0 = no limit)"
              />
              <.input
                type="number"
                name="instagram_max_video_mb"
                id="instagram-video-mb"
                value={@values["instagram_max_video_mb"]}
                label="Largest video stored (MB)"
              />
              <.input
                type="number"
                name="instagram_private_recheck_days"
                id="instagram-private-days"
                value={@values["instagram_private_recheck_days"]}
                label="Days between looks at a private account"
              />
              <.input
                type="number"
                name="instagram_log_days"
                id="instagram-log-days"
                value={@values["instagram_log_days"]}
                label="Days the visit log is kept"
              />
            </div>

            <fieldset>
              <legend class="text-sm font-medium mb-2">What is stored</legend>
              <input type="hidden" name="kinds[]" value="" />
              <div class="flex flex-wrap gap-5">
                <label :for={{k, l} <- [{"photo", "Photos"}, {"video", "Videos"}, {"carousel", "Carousels"}]} class="flex items-center gap-2 cursor-pointer">
                  <input type="checkbox" name="kinds[]" value={k} checked={k in @kinds} class="checkbox checkbox-sm" />
                  {l}
                </label>
              </div>
            </fieldset>

            <p class="text-sm text-base-content/60">
              Files go to the media library "Instagram" (<code>{MediaStore.library_slug()}</code>).
              Where they are kept (this server's disk, Hetzner, S3) is that library's storage
              profile, under
              <.link navigate={Routes.path("/admin/settings/media")} class="link">Settings → Media</.link>.
            </p>
          </div>

          <div class="flex items-center justify-end gap-3 border-t border-base-200 pt-4 mt-5">
            <span :if={@dirty} class="text-sm text-warning mr-auto">Unsaved changes</span>
            <button :if={@dirty} type="button" phx-click="discard" class="btn btn-ghost">Discard</button>
            <button type="submit" class="btn btn-primary" disabled={not @manage}>Save</button>
          </div>
        </.form_section>
      </form>
    </div>
    """
  end
end
