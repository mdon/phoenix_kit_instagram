defmodule PhoenixKitInstagram.Web.AccountLive do
  @moduledoc "One account: its details, its stored media and its recent visits."
  use PhoenixKitWeb, :live_view

  import PhoenixKitInstagram.Web.Helpers

  alias PhoenixKitInstagram.{Accounts, Events, MediaStore}
  alias PhoenixKitInstagram.Workers.Visit

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket), do: Events.subscribe()
    {:ok, socket}
  end

  @impl true
  def handle_params(%{"uuid" => uuid} = params, _url, socket) do
    case Accounts.get(uuid) do
      nil ->
        {:noreply,
         socket
         |> put_flash(:error, "That account is not followed.")
         |> push_navigate(to: accounts_path())}

      account ->
        page = String.to_integer(params["page"] || "1")

        {:noreply,
         socket
         |> assign(page_title: "@" <> account.username, page: page)
         |> load(account)}
    end
  rescue
    ArgumentError -> {:noreply, push_navigate(socket, to: accounts_path())}
  end

  defp load(socket, account) do
    assign(socket,
      account: account,
      media: Accounts.media(account.uuid, socket.assigns[:page] || 1),
      fetches: Accounts.recent_fetches(account.uuid, 15),
      owners: PhoenixKitInstagram.Config.owner_labels([account.owner_ref])
    )
  end

  defp reload(socket), do: load(socket, Accounts.get(socket.assigns.account.uuid))

  @impl true
  def handle_event("fetch_now", _, socket) do
    account = socket.assigns.account

    with true <- manage?(socket),
         {:ok, _} <- Accounts.make_due(account),
         {:ok, _} <- account.uuid |> Visit.new_for() |> Oban.insert() do
      {:noreply, put_flash(socket, :info, "Queued for a visit.")}
    else
      _ -> {:noreply, put_flash(socket, :error, "Could not queue it.")}
    end
  end

  def handle_event("pause", _, socket), do: change(socket, &Accounts.pause/2)
  def handle_event("resume", _, socket), do: change(socket, &Accounts.resume/2)

  def handle_event("remove", _, socket) do
    with true <- manage?(socket),
         {:ok, _} <-
           Accounts.untrack(socket.assigns.account, actor_uuid: PhoenixKitWeb.Actor.uuid(socket)) do
      {:noreply,
       socket
       |> put_flash(:info, "Removed @#{socket.assigns.account.username}.")
       |> push_navigate(to: accounts_path())}
    else
      _ -> {:noreply, put_flash(socket, :error, "Could not remove it.")}
    end
  end

  defp change(socket, fun) do
    with true <- manage?(socket),
         {:ok, account} <- fun.(socket.assigns.account, PhoenixKitWeb.Actor.uuid(socket)) do
      {:noreply, load(socket, account)}
    else
      _ -> {:noreply, put_flash(socket, :error, "Could not change it.")}
    end
  end

  @impl true
  def handle_info({:instagram_account_changed, uuid}, socket) do
    if uuid == socket.assigns.account.uuid and Accounts.get(uuid),
      do: {:noreply, reload(socket)},
      else: {:noreply, socket}
  end

  def handle_info({:instagram_new_media, %{account_uuid: uuid}}, socket) do
    if uuid == socket.assigns.account.uuid,
      do: {:noreply, reload(socket)},
      else: {:noreply, socket}
  end

  def handle_info(_, socket), do: {:noreply, socket}

  defp thumb(media) do
    MediaStore.url(
      if(media.kind == "video",
        do: media.poster_file_uuid || media.file_uuid,
        else: media.file_uuid
      ),
      "small"
    )
  end

  defp page_path(account, page), do: account_path(account) <> "?page=#{page}"

  @impl true
  def render(assigns) do
    assigns = assign(assigns, manage: manage?(assigns))

    ~H"""
    <div class="container mx-auto px-4 py-6 space-y-4">
      <.link navigate={accounts_path()} class="link link-hover text-sm">← Accounts</.link>

      <.form_section title="Account" icon="hero-camera">
        <div class="flex flex-wrap items-start gap-4">
          <img
            :if={@account.profile_picture_file_uuid}
            src={MediaStore.url(@account.profile_picture_file_uuid, "thumbnail")}
            class="w-16 h-16 rounded-full object-cover"
            alt=""
          />
          <dl class="grid grid-cols-[auto_1fr] gap-x-6 gap-y-1 text-sm flex-1">
            <dt class="text-base-content/60">Username</dt>
            <dd>
              <a href={"https://www.instagram.com/#{@account.username}/"} target="_blank" rel="noopener" class="link">
                @{@account.username}
              </a>
              <span :if={@account.is_private} class="badge badge-sm badge-ghost ml-1">private</span>
            </dd>
            <dt class="text-base-content/60">Name</dt>
            <dd>{@account.full_name || "—"}</dd>
            <dt class="text-base-content/60">Owner</dt>
            <dd><.owner ref={@account.owner_ref} owners={@owners} /></dd>
            <dt class="text-base-content/60">Status</dt>
            <dd>
              <.ig_status_badge status={@account.status} />
              <span :if={@account.failure_count > 0} class="text-error text-xs ml-1">
                {@account.failure_count} failed visit(s) in a row
              </span>
            </dd>
            <dt class="text-base-content/60">Last visit</dt>
            <dd>{relative(@account.last_checked_at)}</dd>
            <dt class="text-base-content/60">Last good visit</dt>
            <dd>{relative(@account.last_success_at)}</dd>
            <dt class="text-base-content/60">Next visit</dt>
            <dd>{if @account.status == "paused", do: "paused", else: relative(@account.next_check_at)}</dd>
            <dt :if={@account.last_error} class="text-base-content/60">Last error</dt>
            <dd :if={@account.last_error} class="text-error text-xs break-all">{@account.last_error}</dd>
            <dt :if={@account.folder_uuid} class="text-base-content/60">Files</dt>
            <dd :if={@account.folder_uuid}>
              <.link
                navigate={
                  PhoenixKit.Utils.Routes.path(
                    "/admin/media/library/#{PhoenixKitInstagram.MediaStore.library_slug()}?folder=#{@account.folder_uuid}"
                  )
                }
                class="link"
              >
                Open in Media
              </.link>
            </dd>
          </dl>
          <div :if={@manage} class="flex flex-wrap gap-2">
            <button type="button" phx-click="fetch_now" class="btn btn-sm">Fetch now</button>
            <button :if={@account.status != "paused"} type="button" phx-click="pause" class="btn btn-sm btn-ghost">
              Pause
            </button>
            <button :if={@account.status != "active"} type="button" phx-click="resume" class="btn btn-sm btn-ghost">
              Resume
            </button>
            <button
              type="button"
              phx-click="remove"
              class="btn btn-sm btn-ghost text-error"
              data-confirm={"Stop following @#{@account.username} and delete its stored files and folder? Files another account also uses are kept. This cannot be undone."}
            >
              Remove
            </button>
          </div>
        </div>
      </.form_section>

      <.form_section title={"Media (#{@media.total})"} icon="hero-photo">
        <p :if={@media.entries == []} class="text-sm text-base-content/60">Nothing stored yet.</p>
        <div class="grid grid-cols-3 sm:grid-cols-4 md:grid-cols-6 lg:grid-cols-8 gap-2">
          <a
            :for={m <- @media.entries}
            href={"https://www.instagram.com/p/#{m.post.shortcode}/"}
            target="_blank"
            rel="noopener"
            class="relative block aspect-square bg-base-200 rounded overflow-hidden"
            title={m.alt_text || m.post.caption}
          >
            <img :if={thumb(m)} src={thumb(m)} class="w-full h-full object-cover" loading="lazy" alt={m.alt_text || ""} />
            <span :if={m.kind == "video"} class="absolute top-1 right-1 badge badge-xs badge-neutral">video</span>
            <span
              :if={m.post.kind == "carousel"}
              class="absolute bottom-1 right-1 badge badge-xs badge-neutral"
            >
              {m.position}/{m.post.frames_expected}
            </span>
          </a>
        </div>
        <div :if={@media.pages > 1} class="join mt-3">
          <.link
            :for={p <- 1..@media.pages}
            patch={page_path(@account, p)}
            class={["join-item btn btn-sm", p == @media.page && "btn-active"]}
          >
            {p}
          </.link>
        </div>
      </.form_section>

      <.form_section title="Recent visits" icon="hero-clock">
        <p :if={@fetches == []} class="text-sm text-base-content/60">No visits yet.</p>
        <.table_default :if={@fetches != []} id="instagram-fetches" size="sm" fit>
          <.table_default_header>
            <.table_default_row>
              <.table_default_header_cell lead>When</.table_default_header_cell>
              <.table_default_header_cell>Kind</.table_default_header_cell>
              <.table_default_header_cell>Result</.table_default_header_cell>
              <.table_default_header_cell>New posts</.table_default_header_cell>
              <.table_default_header_cell>New files</.table_default_header_cell>
              <.table_default_header_cell priority={2}>API calls</.table_default_header_cell>
            </.table_default_row>
          </.table_default_header>
          <.table_default_body>
            <.table_default_row :for={f <- @fetches}>
              <.table_default_cell lead>
                {relative(f.started_at)}
                <span :if={f.error} class="block text-xs text-error truncate" title={f.error}>{f.error}</span>
              </.table_default_cell>
              <.table_default_cell>{f.kind}</.table_default_cell>
              <.table_default_cell>
                <span class={["badge badge-sm", f.result == "ok" && "badge-success", f.result == "error" && "badge-error"]}>
                  {f.result}
                </span>
              </.table_default_cell>
              <.table_default_cell>{f.new_posts}</.table_default_cell>
              <.table_default_cell>{f.new_media}</.table_default_cell>
              <.table_default_cell>{f.api_calls}</.table_default_cell>
            </.table_default_row>
          </.table_default_body>
        </.table_default>
      </.form_section>
    </div>
    """
  end
end
