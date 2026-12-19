defmodule PhoenixKitInstagram.Web.AccountsLive do
  @moduledoc """
  The followed accounts: search; filters by status, owner kind, private and
  "no good visit for N days"; add one or many; fetch a post or a profile by
  URL; CSV export; per-row actions.
  """
  use PhoenixKitWeb, :live_view

  import PhoenixKitInstagram.Web.Helpers

  alias PhoenixKitInstagram.{Accounts, Crawler, Events}
  alias PhoenixKitInstagram.Schemas.Account
  alias PhoenixKitInstagram.Workers.Visit

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket), do: Events.subscribe()

    {:ok,
     assign(socket,
       page_title: "Accounts",
       adding: false,
       add_error: nil,
       fetching_post: false,
       post_busy: false,
       post_error: nil,
       csv_href: nil
     )}
  end

  @impl true
  def handle_params(params, _url, socket) do
    params = Map.take(params, ~w(q status owner private stale page))
    {:noreply, socket |> assign(params: params) |> load()}
  end

  defp load(socket) do
    result = Accounts.list(socket.assigns.params)

    assign(socket,
      result: result,
      counts: Accounts.counts(),
      owner_counts: Accounts.counts_by_owner(),
      owners: PhoenixKitInstagram.Config.owner_labels(Enum.map(result.entries, & &1.owner_ref))
    )
  end

  @impl true
  def handle_event("filter", params, socket) do
    clean =
      params
      |> Map.take(~w(q status owner private stale))
      |> Enum.reject(fn {_, v} -> v in [nil, ""] end)
      |> Map.new()

    {:noreply, push_patch(socket, to: accounts_path(clean))}
  end

  def handle_event("open_add", _, socket),
    do: {:noreply, assign(socket, adding: manage?(socket), add_error: nil)}

  def handle_event("close_add", _, socket), do: {:noreply, assign(socket, adding: false)}

  def handle_event("add", %{"usernames" => text}, socket) do
    if manage?(socket) do
      result = Accounts.track_many(text, actor_uuid: PhoenixKitWeb.Actor.uuid(socket))

      case result do
        %{added: [], existing: [], invalid: []} ->
          {:noreply, assign(socket, add_error: "Enter at least one username or profile URL.")}

        %{added: [], existing: [], invalid: bad} ->
          {:noreply, assign(socket, add_error: "Not a valid username: " <> Enum.join(bad, ", "))}

        %{added: added, existing: existing, invalid: bad} ->
          parts =
            [
              added != [] && "following #{length(added)} new account(s)",
              existing != [] && "#{length(existing)} already followed",
              bad != [] && "skipped as invalid: #{Enum.join(bad, ", ")}"
            ]
            |> Enum.filter(& &1)
            |> Enum.join("; ")

          {:noreply,
           socket
           |> assign(adding: false)
           |> put_flash(
             :info,
             String.capitalize(parts) <> ". New accounts are visited at the next scheduler run."
           )
           |> load()}
      end
    else
      {:noreply, socket}
    end
  end

  def handle_event("export", _, socket) do
    if manage?(socket) do
      csv = Accounts.all(socket.assigns.params) |> to_csv()

      {:noreply,
       assign(socket,
         csv_href: "data:text/csv;charset=utf-8," <> URI.encode(csv, &URI.char_unreserved?/1)
       )}
    else
      {:noreply, socket}
    end
  end

  def handle_event("close_export", _, socket), do: {:noreply, assign(socket, csv_href: nil)}

  def handle_event("open_fetch_post", _, socket),
    do: {:noreply, assign(socket, fetching_post: manage?(socket), post_error: nil)}

  def handle_event("close_fetch_post", _, socket),
    do: {:noreply, assign(socket, fetching_post: false, post_busy: false)}

  def handle_event("fetch_post", %{"url" => url} = params, socket) do
    if manage?(socket) and String.trim(url) != "" do
      opts = [follow: params["follow"] == "true", actor_uuid: PhoenixKitWeb.Actor.uuid(socket)]

      {:noreply,
       socket
       |> assign(post_busy: true, post_error: nil)
       |> start_async(:fetch_post, fn -> Crawler.fetch_post(url, opts) end)}
    else
      {:noreply, socket}
    end
  end

  def handle_event("fetch_now", %{"uuid" => uuid}, socket) do
    with true <- manage?(socket),
         %Account{} = account <- Accounts.get(uuid),
         :ok <- not_paused(account),
         {:ok, _} <- Accounts.make_due(account),
         {:ok, job} <- uuid |> Visit.new_for() |> Oban.insert() do
      text =
        if job.conflict?,
          do: "@#{account.username} already has a visit queued.",
          else: "@#{account.username} is queued for a visit."

      {:noreply, put_flash(socket, :info, text)}
    else
      {:error, :paused} ->
        {:noreply, put_flash(socket, :error, "It is paused: resume it to fetch it.")}

      _ ->
        {:noreply, put_flash(socket, :error, "Could not queue it.")}
    end
  end

  def handle_event("pause", %{"uuid" => uuid}, socket),
    do: change(socket, uuid, &Accounts.pause/2, "paused")

  def handle_event("resume", %{"uuid" => uuid}, socket),
    do: change(socket, uuid, &Accounts.resume/2, "resumed")

  def handle_event("remove", %{"uuid" => uuid}, socket) do
    with true <- manage?(socket),
         %Account{} = account <- Accounts.get(uuid),
         {:ok, _} <- Accounts.untrack(account, actor_uuid: PhoenixKitWeb.Actor.uuid(socket)) do
      {:noreply,
       socket |> put_flash(:info, "Removed @#{account.username} and its media.") |> load()}
    else
      _ -> {:noreply, put_flash(socket, :error, "Could not remove it.")}
    end
  end

  defp change(socket, uuid, fun, word) do
    with true <- manage?(socket),
         %Account{} = account <- Accounts.get(uuid),
         {:ok, _} <- fun.(account, PhoenixKitWeb.Actor.uuid(socket)) do
      {:noreply, socket |> put_flash(:info, "@#{account.username} #{word}.") |> load()}
    else
      _ -> {:noreply, put_flash(socket, :error, "Could not change it.")}
    end
  end

  @impl true
  def handle_async(:fetch_post, {:ok, {:ok, account, :visit_queued}}, socket) do
    {:noreply,
     socket
     |> assign(fetching_post: false, post_busy: false)
     |> put_flash(:info, "@#{account.username} is queued for a visit now.")
     |> load()}
  end

  def handle_async(:fetch_post, {:ok, {:ok, account, uuids}}, socket) do
    {:noreply,
     socket
     |> assign(fetching_post: false, post_busy: false)
     |> put_flash(:info, "Fetched: #{length(uuids)} new file(s) for @#{account.username}.")
     |> load()}
  end

  def handle_async(:fetch_post, {:ok, {:error, reason}}, socket),
    do: {:noreply, assign(socket, post_busy: false, post_error: error_text(reason))}

  def handle_async(:fetch_post, {:exit, reason}, socket),
    do: {:noreply, assign(socket, post_busy: false, post_error: error_text(reason))}

  @impl true
  def handle_info({:instagram_account_changed, _}, socket), do: {:noreply, load(socket)}
  def handle_info({:instagram_new_media, _}, socket), do: {:noreply, socket}
  def handle_info(_, socket), do: {:noreply, socket}

  @csv_columns ~w(username full_name status owner_ref is_private is_verified follower_count
                  following_count posts_count media_count last_success_at last_error)a

  defp to_csv(accounts) do
    rows =
      Enum.map(accounts, fn a ->
        Enum.map_join(@csv_columns, ",", fn c -> a |> Map.get(c) |> csv_cell() end)
      end)

    Enum.join([Enum.join(@csv_columns, ",") | rows], "\r\n") <> "\r\n"
  end

  defp csv_cell(nil), do: ""
  defp csv_cell(%DateTime{} = d), do: DateTime.to_iso8601(d)

  defp csv_cell(v) do
    s = to_string(v)
    # = + - @ first (also after spaces, a tab or a line break, or in their
    # full-width forms) would run as a formula in a spreadsheet.
    s =
      if String.match?(s, ~r/^[\s\x{3000}]*[=+\-@\x{FF1D}\x{FF0B}\x{FF0D}\x{FF20}]|^[\t\r]/u),
        do: "'" <> s,
        else: s

    if String.contains?(s, [",", "\"", "\n", "\r"]),
      do: "\"" <> String.replace(s, "\"", "\"\"") <> "\"",
      else: s
  end

  defp owner_label("none"), do: "No owner"
  defp owner_label(kind), do: String.capitalize(kind)

  @impl true
  def render(assigns) do
    assigns = assign(assigns, manage: manage?(assigns))

    ~H"""
    <div class="container mx-auto px-4 py-6 space-y-4">
      <div class="flex flex-wrap items-center gap-2">
        <form id="instagram-filter" phx-change="filter" phx-submit="filter" class="flex flex-wrap items-center gap-2 flex-1">
          <label class="input input-sm w-64">
            <.icon name="hero-magnifying-glass" class="w-4 h-4 opacity-50" />
            <input
              type="search"
              name="q"
              value={@params["q"]}
              placeholder="Search username, name or owner"
              phx-debounce="300"
            />
          </label>
          <select name="status" class="select select-sm w-auto">
            <option value="" selected={@params["status"] in [nil, ""]}>All ({Enum.sum(Map.values(@counts))})</option>
            <option :for={s <- Account.statuses()} value={s} selected={@params["status"] == s}>
              {status_label(s)} ({Map.get(@counts, s, 0)})
            </option>
          </select>
          <select :if={map_size(@owner_counts) > 1} name="owner" class="select select-sm w-auto">
            <option value="" selected={@params["owner"] in [nil, ""]}>Any owner</option>
            <option :for={{kind, n} <- Enum.sort(@owner_counts)} value={kind} selected={@params["owner"] == kind}>
              {owner_label(kind)} ({n})
            </option>
          </select>
          <select name="stale" class="select select-sm w-auto">
            <option value="" selected={@params["stale"] in [nil, ""]}>Any last visit</option>
            <option :for={d <- [1, 2, 3, 7]} value={d} selected={@params["stale"] == to_string(d)}>
              No good visit for {d}+ day{if d > 1, do: "s"}
            </option>
          </select>
          <label class="label cursor-pointer gap-2 text-sm">
            <input type="checkbox" name="private" value="1" class="checkbox checkbox-sm" checked={@params["private"] == "1"} />
            Private only
          </label>
        </form>
        <button :if={@manage} type="button" phx-click="export" class="btn btn-ghost btn-sm">
          Export CSV
        </button>
        <button :if={@manage} type="button" phx-click="open_fetch_post" class="btn btn-ghost btn-sm">
          Fetch by URL
        </button>
        <button :if={@manage} type="button" phx-click="open_add" class="btn btn-primary btn-sm">
          Add account
        </button>
      </div>

      <.table_default id="instagram-accounts" size="sm" fit>
        <.table_default_header>
          <.table_default_row>
            <.table_default_header_cell lead>Account</.table_default_header_cell>
            <.table_default_header_cell priority={4}>Owner</.table_default_header_cell>
            <.table_default_header_cell priority={6}>Followers</.table_default_header_cell>
            <.table_default_header_cell priority={2}>Media</.table_default_header_cell>
            <.table_default_header_cell priority={3}>Last visit</.table_default_header_cell>
            <.table_default_header_cell priority={5}>Next</.table_default_header_cell>
            <.table_default_header_cell priority={1}>Status</.table_default_header_cell>
            <.table_default_header_cell />
          </.table_default_row>
        </.table_default_header>
        <.table_default_body>
          <.table_default_row :for={a <- @result.entries}>
            <.table_default_cell lead>
              <.link navigate={account_path(a)} class="link link-hover font-medium block truncate">
                @{a.username}
              </.link>
              <span :if={a.full_name} class="block text-xs text-base-content/60 truncate">{a.full_name}</span>
            </.table_default_cell>
            <.table_default_cell class="text-sm"><.owner ref={a.owner_ref} owners={@owners} /></.table_default_cell>
            <.table_default_cell>{compact(a.follower_count)}</.table_default_cell>
            <.table_default_cell>{a.media_count}</.table_default_cell>
            <.table_default_cell>{relative(a.last_checked_at)}</.table_default_cell>
            <.table_default_cell>{if a.status == "paused", do: "—", else: relative(a.next_check_at)}</.table_default_cell>
            <.table_default_cell>
              <.ig_status_badge status={a.status} />
              <span :if={a.failure_count > 0} class="text-xs text-error ml-1" title={a.last_error}>
                ×{a.failure_count}
              </span>
              <span :if={a.is_private} class="badge badge-sm badge-ghost ml-1">private</span>
            </.table_default_cell>
            <.table_default_cell class="text-right">
              <.table_row_menu id={"row-menu-#{a.uuid}"}>
                <.table_row_menu_link navigate={account_path(a)} icon="hero-eye" label="Open" />
                <%= if @manage do %>
                  <.table_row_menu_button
                    icon="hero-arrow-path"
                    label="Fetch now"
                    phx-click="fetch_now"
                    phx-value-uuid={a.uuid}
                  />
                  <.table_row_menu_button
                    :if={a.status != "paused"}
                    icon="hero-pause"
                    label="Pause"
                    phx-click="pause"
                    phx-value-uuid={a.uuid}
                  />
                  <.table_row_menu_button
                    :if={a.status != "active"}
                    icon="hero-play"
                    label="Resume"
                    phx-click="resume"
                    phx-value-uuid={a.uuid}
                  />
                  <.table_row_menu_divider />
                  <.table_row_menu_button
                    icon="hero-trash"
                    label="Remove"
                    variant="error"
                    confirm={"Stop following @#{a.username} and delete its stored files and folder? Files another account also uses are kept. This cannot be undone."}
                    phx-click="remove"
                    phx-value-uuid={a.uuid}
                  />
                <% end %>
              </.table_row_menu>
            </.table_default_cell>
          </.table_default_row>
          <.table_default_row :if={@result.entries == []}>
            <.table_default_cell colspan={8} class="text-center text-base-content/60 py-8">
              No accounts{if @params != %{}, do: " match", else: " yet"}.
            </.table_default_cell>
          </.table_default_row>
        </.table_default_body>
      </.table_default>

      <div :if={@result.pages > 1} class="flex items-center justify-between text-sm">
        <span class="text-base-content/60">{@result.total} accounts</span>
        <div class="join">
          <.link
            :for={p <- 1..@result.pages}
            patch={accounts_path(Map.put(@params, "page", p))}
            class={["join-item btn btn-sm", p == @result.page && "btn-active"]}
          >
            {p}
          </.link>
        </div>
      </div>

      <div :if={@adding} class="modal modal-open" phx-window-keydown="close_add" phx-key="Escape">
        <div class="modal-box max-w-md">
          <h3 class="font-semibold text-lg mb-1">Add accounts</h3>
          <p class="text-sm text-base-content/60 mb-3">
            One or many: usernames or profile URLs, one per line or separated by commas.
          </p>
          <form id="instagram-add" phx-submit="add" class="space-y-3">
            <textarea
              name="usernames"
              id="instagram-add-usernames"
              rows="5"
              class="textarea w-full font-mono text-sm"
              placeholder={"@name\nhttps://www.instagram.com/other.name/"}
            ></textarea>
            <p :if={@add_error} class="text-sm text-error">{@add_error}</p>
            <div class="modal-action">
              <button type="button" phx-click="close_add" class="btn btn-ghost">Cancel</button>
              <button type="submit" class="btn btn-primary">Add</button>
            </div>
          </form>
        </div>
        <div class="modal-backdrop" phx-click="close_add"></div>
      </div>

      <div :if={@fetching_post} class="modal modal-open" phx-window-keydown="close_fetch_post" phx-key="Escape">
        <div class="modal-box max-w-md">
          <h3 class="font-semibold text-lg mb-1">Fetch by URL</h3>
          <p class="text-sm text-base-content/60 mb-3">
            A post or reel: its photos and videos are stored now. A profile URL of a
            followed account: it is visited now.
          </p>
          <form id="instagram-fetch-post" phx-submit="fetch_post" class="space-y-3">
            <.input
              name="url"
              id="instagram-fetch-post-url"
              value=""
              label="Post, reel or profile URL"
              placeholder="https://www.instagram.com/p/…"
            />
            <label class="label cursor-pointer justify-start gap-2 text-sm">
              <input type="checkbox" name="follow" value="true" class="checkbox checkbox-sm" />
              Follow the post's account if it isn't followed yet
            </label>
            <p :if={@post_error} class="text-sm text-error">{@post_error}</p>
            <div class="modal-action">
              <button type="button" phx-click="close_fetch_post" class="btn btn-ghost">Cancel</button>
              <button type="submit" class="btn btn-primary" disabled={@post_busy}>
                <span :if={@post_busy} class="loading loading-spinner loading-xs"></span> Fetch
              </button>
            </div>
          </form>
        </div>
        <div class="modal-backdrop" phx-click="close_fetch_post"></div>
      </div>

      <div :if={@csv_href} class="modal modal-open" phx-window-keydown="close_export" phx-key="Escape">
        <div class="modal-box max-w-sm">
          <h3 class="font-semibold text-lg mb-3">Export accounts</h3>
          <p class="text-sm text-base-content/60">The accounts matching the current filters.</p>
          <div class="modal-action">
            <button type="button" phx-click="close_export" class="btn btn-ghost">Close</button>
            <a href={@csv_href} download="instagram-accounts.csv" class="btn btn-primary" phx-click="close_export">
              Download CSV
            </a>
          </div>
        </div>
        <div class="modal-backdrop" phx-click="close_export"></div>
      </div>
    </div>
    """
  end

  defp not_paused(%{status: "paused"}), do: {:error, :paused}
  defp not_paused(_), do: :ok
end
