defmodule PhoenixKitInstagram.Web.Components do
  @moduledoc ~S"""
  Components a host application can put on its own pages.

      <PhoenixKitInstagram.Web.Components.feed
        entries={PhoenixKitInstagram.Feed.latest(owner_ref: "artist:#{@artist.uuid}", limit: 9, first_frame_only: true)} />

  `feed/1` is a plain square grid, linking each picture to its post on
  Instagram; pass `link={:none}` for no links, or `columns` for the grid's
  column classes.
  """
  use Phoenix.Component

  attr(:entries, :list, required: true, doc: "from `PhoenixKitInstagram.Feed.latest/1`")
  attr(:columns, :string, default: "grid-cols-3 sm:grid-cols-4 lg:grid-cols-6")
  attr(:link, :any, default: :instagram, doc: ":instagram or :none")
  attr(:class, :string, default: nil)
  attr(:empty, :string, default: nil, doc: "text when there is nothing to show")

  def feed(assigns) do
    ~H"""
    <div :if={@entries == [] and @empty} class="text-sm text-base-content/60">{@empty}</div>
    <div :if={@entries != []} class={["grid gap-1", @columns, @class]}>
      <%= for e <- @entries do %>
        <a
          :if={@link == :instagram and is_binary(e.permalink)}
          href={e.permalink}
          target="_blank"
          rel="noopener"
          class="relative block aspect-square overflow-hidden bg-base-200"
        >
          <.tile entry={e} />
        </a>
        <div
          :if={not (@link == :instagram and is_binary(e.permalink))}
          class="relative block aspect-square overflow-hidden bg-base-200"
        >
          <.tile entry={e} />
        </div>
      <% end %>
    </div>
    """
  end

  attr(:entry, :map, required: true)

  defp tile(assigns) do
    ~H"""
    <img
      :if={@entry.thumb_url}
      src={@entry.thumb_url}
      alt={@entry.alt || ""}
      loading="lazy"
      class="h-full w-full object-cover"
    />
    <%!-- A video stored without its cover picture: the video's first frame. --%>
    <video
      :if={!@entry.thumb_url and @entry.kind == :video and @entry.url}
      src={@entry.url}
      muted
      preload="metadata"
      playsinline
      class="h-full w-full object-cover"
    />
    <span
      :if={@entry.kind == :video}
      class="absolute right-1 top-1 rounded bg-black/60 px-1 text-xs text-white"
    >
      ▶
    </span>
    """
  end
end
