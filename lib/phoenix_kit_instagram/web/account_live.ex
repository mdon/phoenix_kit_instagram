defmodule PhoenixKitInstagram.Web.AccountLive do
  @moduledoc """
  One account: its profile (with follower numbers over time), its own
  options, its stored media and its recent visits.
  """
  use PhoenixKitWeb, :live_view

  import PhoenixKitInstagram.Web.Helpers

  alias PhoenixKitInstagram.{Accounts, Config, Events, Feed, MediaStore}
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
    # A page number or an id that is not one: back to the list.
    _ in [ArgumentError, Ecto.Query.CastError] ->
      {:noreply, push_navigate(socket, to: accounts_path())}
  end

  defp load(socket, account) do
    assign(socket,
      account: account,
      media: Accounts.media(account.uuid, socket.assigns[:page] || 1),
      fetches: Accounts.recent_fetches(account.uuid, 15),
      history: Accounts.follower_history(account.uuid, 90),
      options_form: options_form(account),
      owners: PhoenixKitInstagram.Config.owner_labels([account.owner_ref])
    )
  end

  defp reload(socket), do: load(socket, Accounts.get(socket.assigns.account.uuid))

  @impl true
  def handle_event("fetch_now", _, socket) do
    account = socket.assigns.account

    with true <- manage?(socket),
         :ok <- not_paused(account),
         {:ok, _} <- Accounts.make_due(account),
         {:ok, job} <- account.uuid |> Visit.new_for() |> Oban.insert() do
      {:noreply,
       put_flash(
         socket,
         :info,
         if(job.conflict?, do: "A visit is already queued.", else: "Queued for a visit.")
       )}
    else
      {:error, :paused} ->
        {:noreply, put_flash(socket, :error, "It is paused: resume it to fetch it.")}

      _ ->
        {:noreply, put_flash(socket, :error, "Could not queue it.")}
    end
  end

  def handle_event("save_options", %{"options" => params}, socket) do
    if manage?(socket) do
      params = Map.put_new(params, "kinds", [])
      kinds = Enum.filter(params["kinds"], &(&1 != ""))

      attrs = %{
        "kinds" => if(params["kinds_mode"] == "own", do: kinds, else: nil),
        "interval_hours" => params["interval_hours"],
        "store_files" => params["store_files"] == "true"
      }

      case Accounts.update_options(
             socket.assigns.account,
             attrs,
             PhoenixKitWeb.Actor.uuid(socket)
           ) do
        {:ok, account} ->
          {:noreply, socket |> put_flash(:info, "Options saved.") |> load(account)}

        {:error, :no_kinds} ->
          {:noreply,
           put_flash(socket, :error, "Pick at least one kind of post, or pause the account.")}

        {:error, :invalid_interval} ->
          {:noreply, put_flash(socket, :error, "The interval must be a whole number of hours.")}

        {:error, _} ->
          {:noreply, put_flash(socket, :error, "Could not save the options.")}
      end
    else
      {:noreply, socket}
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
    cond do
      uuid != socket.assigns.account.uuid -> {:noreply, socket}
      Accounts.get(uuid) -> {:noreply, reload(socket)}
      # Removed meanwhile (by someone else): back to the list.
      true -> {:noreply, push_navigate(socket, to: accounts_path())}
    end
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

  defp options_form(account) do
    to_form(
      %{
        "kinds_mode" => if(account.kinds in [nil, ""], do: "default", else: "own"),
        "kinds" => Accounts.kinds_for(account),
        "interval_hours" => account.interval_hours && to_string(account.interval_hours),
        "store_files" => account.store_files != false
      },
      as: :options
    )
  end

  defp post_title(m) do
    numbers =
      [
        m.post.like_count && "#{m.post.like_count} likes",
        m.post.comment_count && "#{m.post.comment_count} comments",
        m.post.view_count && "#{m.post.view_count} views"
      ]
      |> Enum.filter(& &1)
      |> Enum.join(" · ")

    [m.alt_text || m.post.caption, numbers] |> Enum.reject(&(&1 in [nil, ""])) |> Enum.join("\n")
  end

  # First, lowest, highest and latest of the last 90 days.
  defp history_summary([]), do: nil

  defp history_summary(history) do
    counts = history |> Enum.map(&elem(&1, 1)) |> Enum.reject(&is_nil/1)

    if counts == [] do
      nil
    else
      {first_day, first} = Enum.find(history, fn {_, c} -> c end)
      {_last_day, last} = history |> Enum.reverse() |> Enum.find(fn {_, c} -> c end)
      %{since: first_day, first: first, last: last, change: last - first, days: length(counts)}
    end
  end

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
            <dd>
              {@account.full_name || "—"}
              <span :if={@account.is_verified} class="badge badge-sm badge-info ml-1">verified</span>
              <span :if={@account.category} class="text-base-content/60 ml-1">· {@account.category}</span>
            </dd>
            <dt :if={@account.biography} class="text-base-content/60">Bio</dt>
            <dd :if={@account.biography} class="whitespace-pre-line">{@account.biography}</dd>
            <dt :if={@account.external_url} class="text-base-content/60">Link</dt>
            <dd :if={@account.external_url} class="break-all">
              <a
                :if={web_url?(@account.external_url)}
                href={@account.external_url}
                target="_blank"
                rel="noopener nofollow"
                class="link"
              >
                {@account.external_url}
              </a>
              <span :if={!web_url?(@account.external_url)}>{@account.external_url}</span>
            </dd>
            <dt class="text-base-content/60">Followers</dt>
            <dd>
              {compact(@account.follower_count)}
              <span class="text-base-content/60">
                · following {compact(@account.following_count)} · {compact(@account.posts_count)} posts
              </span>
              <span :if={s = history_summary(@history)} class="block text-xs text-base-content/60">
                {if s.change >= 0, do: "+", else: ""}{s.change} since {Calendar.strftime(s.since, "%d %b")} ({s.days} days recorded)
              </span>
            </dd>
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
            <dd>
              {cond do
                @account.status == "paused" and @account.paused_by == "owner" ->
                  "paused: its owner is unpublished or uses another handle"
                @account.status == "paused" -> "paused by staff"
                @account.status == "gone" -> "not visited: Instagram says it no longer exists (resume to try again)"
                true -> relative(@account.next_check_at)
              end}
            </dd>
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

      <.form_section :if={@manage} title="Options for this account" icon="hero-adjustments-horizontal">
        <.form for={@options_form} id="instagram-account-options" phx-submit="save_options" class="space-y-4">
          <div>
            <span class="block text-sm font-medium text-base-content/70 mb-2">What is stored</span>
            <div class="flex flex-wrap items-center gap-4 text-sm">
              <label class="label cursor-pointer gap-2">
                <input type="radio" name="options[kinds_mode]" value="default" class="radio radio-sm" checked={@options_form[:kinds_mode].value == "default"} />
                As in the settings ({Enum.join(Config.fetch_kinds(), ", ")})
              </label>
              <label class="label cursor-pointer gap-2">
                <input type="radio" name="options[kinds_mode]" value="own" class="radio radio-sm" checked={@options_form[:kinds_mode].value == "own"} />
                Only:
              </label>
              <input type="hidden" name="options[kinds][]" value="" />
              <label :for={k <- ~w(photo video carousel)} class="label cursor-pointer gap-1">
                <input type="checkbox" name="options[kinds][]" value={k} class="checkbox checkbox-sm" checked={k in @options_form[:kinds].value} />
                {k}s
              </label>
            </div>
          </div>
          <div class="flex flex-wrap items-end gap-6">
            <label class="block">
              <span class="block text-sm font-medium text-base-content/70 mb-2">Hours between visits</span>
              <input
                type="number"
                min="1"
                max="720"
                name="options[interval_hours]"
                value={@options_form[:interval_hours].value}
                placeholder={"#{Config.check_interval_hours()} (settings)"}
                class="input input-sm w-40"
              />
            </label>
            <label class="label cursor-pointer gap-2 text-sm">
              <input type="hidden" name="options[store_files]" value="false" />
              <input type="checkbox" name="options[store_files]" value="true" class="checkbox checkbox-sm" checked={@options_form[:store_files].value} />
              Download files (off: keep posts, captions and numbers only)
            </label>
          </div>
          <div class="flex justify-end">
            <button type="submit" class="btn btn-primary btn-sm">Save options</button>
          </div>
        </.form>
      </.form_section>

      <.form_section title={"Media (#{@media.total})"} icon="hero-photo">
        <p :if={@media.entries == []} class="text-sm text-base-content/60">Nothing stored yet.</p>
        <div class="grid grid-cols-3 sm:grid-cols-4 md:grid-cols-6 lg:grid-cols-8 gap-2">
          <a
            :for={m <- @media.entries}
            href={Feed.permalink(m.post)}
            target="_blank"
            rel="noopener"
            class="relative block aspect-square bg-base-200 rounded overflow-hidden"
            title={post_title(m)}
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

  # The link comes from Instagram: only a web address becomes a link.
  defp web_url?(url) when is_binary(url) do
    case URI.parse(url) do
      %URI{scheme: scheme, host: host}
      when scheme in ["http", "https"] and is_binary(host) and host != "" ->
        true

      _ ->
        false
    end
  end

  defp web_url?(_), do: false

  defp not_paused(%{status: "paused"}), do: {:error, :paused}
  defp not_paused(_), do: :ok
end
