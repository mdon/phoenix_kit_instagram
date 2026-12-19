# PhoenixKitInstagram

An Instagram importer for [PhoenixKit](https://github.com/BeamLabEU/phoenix_kit).

It follows public Instagram accounts and copies their new posts into a PhoenixKit
storage library about once a day per account: photos, videos (with a poster image)
and carousels frame by frame, with captions and alt text.

> **Not an official BeamLabEU module.** Built for theagents.club and shared in case
> it is useful to someone else. Issues and pull requests are welcome.

## What it does

- Keeps a list of accounts with a schedule: every 5 minutes the next due accounts
  are visited (10 by default, more when a backlog builds up), each about every 24 hours.
  An account can have its own interval, its own kinds of post (photos, videos,
  carousels), and can keep posts without downloading files.
- On each visit it reads the profile (bio, link, follower numbers, one row a day for
  history), then pages back through the newest posts until it reaches what it already
  has (3 pages at most by default). Pinned posts don't stop it. When the page limit,
  the budget or an error cuts a walk short, the place is kept and later visits go on
  from there until the gap is closed, so posts made while the crawler was stopped are
  caught up.
- Likes, comments, views, caption, hashtags, mentions, tagged people, coauthors and
  location are stored and refreshed on later visits.
- A post two followed accounts share (a collab) is stored for both; its file once.
- A failing account backs off on its own (1×, 2×, 4×, 8×, then 16× the interval).
  After three failures in a row it is marked *failing*; "user not found" twice marks it
  *gone*. It never stops the others. Owners and admins get a notification.
- Trouble that is not the account's fault (key refused, rate limit) holds the whole
  crawler for a while instead of counting against accounts. Staff can lift it.
- Daily API call budget, checked before each visit and each page. Visits running at
  the same time can go a few calls over it.
- Files go into one storage library, **Instagram**. Its storage profile decides where
  they live (local disk, Hetzner, S3, R2 …). Moving them later is a setting under
  Settings → Media, not a code change. Downloads are raster images and common video
  formats only, from Instagram's CDNs by default (`:media_hosts`, below).
- Each account has a folder ("@username") in the library, and every file gets a title,
  alt text and description in PhoenixKit's own fields, so the media browser, pickers and
  galleries show them. A file another account already stored gets a shortcut in this
  account's folder. Text written by staff is never overwritten.
- Removing an account deletes its rows and its folder. Its files are handed to core's
  orphan cleanup, which moves a file to the trash a minute later only if nothing at all
  uses it then (another account, another module through its `file_references/0`, or
  the host's own tables through core's `:file_reference_sources` config).
  From the trash it can be restored until core's daily prune.
- Admin pages:
  - **Instagram → Accounts:** search and filters (status, owner, private, not visited
    for N days), add one or many, fetch now, pause, resume, remove, fetch a single post
    by URL, CSV export.
  - **The account page:** profile details, follower change, its options, its media, its
    visits and its last error.
  - **Instagram → Status:** on/off switch, hold, plan quota, today's numbers, 30-day chart.
  - **Settings → Instagram.**

## Where the data comes from

Data comes from a scraping API behind a small behaviour, `PhoenixKitInstagram.Provider`.
Changing provider means writing one adapter.

The included adapter is **Social API** on RapidAPI (`social-api4.p.rapidapi.com`); it
needs no Instagram login. Add the key once under Settings → Integrations → "RapidAPI",
then choose that connection under Settings → Instagram.

Not yet checked against the live API: paging past the first page (it passes back the
answer's `pagination_token`). The first page follows the request and response handling
of a crawler that has run in production for years.

## Installing

Add the dependency (it is not on Hex):

```elixir
{:phoenix_kit_instagram, github: "mdon/phoenix_kit_instagram"}
```

Then:

```bash
mix deps.get
mix phoenix_kit.update   # creates the tables, adds the `instagram` Oban queue and the cron entry
```

Switch the module on under Admin → Modules.

## For the host application

```elixir
# Follow an account; owner_ref is the host's own reference, "kind:id" (e.g. "artist:<uuid>").
# An account already followed keeps the owner it has.
PhoenixKitInstagram.Accounts.track("someone", owner_ref: "artist:" <> artist.uuid)

# Keep one owner's account in step with your record, on every save:
PhoenixKitInstagram.Accounts.sync_owner("artist:" <> artist.uuid, artist.instagram_handle)
# {:ok, account} — followed (resumed if this call paused it before); the owner's other accounts paused
# {:ok, nil} — handle nil or "": the owner's accounts paused (unpublished, deleted)
# {:error, :invalid_handle} or {:error, {:owner_conflict, other_ref}} — nothing changed

# Read stored media for a page (unknown options raise; paused-by-owner and gone accounts
# are left out unless include_hidden: true):
PhoenixKitInstagram.Feed.latest(owner_ref: "artist:" <> artist.uuid, first_frame_only: true, limit: 9)
PhoenixKitInstagram.Feed.latest(hashtag: "fashionweek", limit: 30)

# …and render a grid of them:
# <PhoenixKitInstagram.Web.Components.feed entries={@entries} />

# Hear about new media.
PhoenixKitInstagram.Events.subscribe()
# => {:instagram_new_media, %{account_uuid: _, username: _, owner_ref: _, media_uuids: [...]}}

# An account's media, newest first.
PhoenixKitInstagram.Accounts.media(account.uuid, page)
```

Settings in your config:

```elixir
config :phoenix_kit_instagram,
  # labels and links for the owner column: refs -> %{ref => {label, path_or_nil}}
  owner_resolver: {MyApp.Instagram, :owners},
  # hosts files may be downloaded from (suffixes), or :any for a provider that proxies media
  media_hosts: ["cdninstagram.com", "fbcdn.net"]
```

The module's file references are checked by core's orphan cleanup in the `public`
schema only, as core looks there; install it in `public`.

If your app keeps its own records of these files (a curated selection, say), declare
those columns in core's config, or the orphan cleanup will not see them: core reads a
module's `file_references/0` only for tables named `phoenix_kit_*`.

```elixir
config :phoenix_kit, :file_reference_sources, [{"my_picks", :file_uuid}]
```

For development without an API key, point the module at your own stand-in provider:

```elixir
# config/dev.exs
config :phoenix_kit_instagram, provider: MyApp.FakeInstagramProvider
```

## Tables

| Table | Holds |
|---|---|
| `phoenix_kit_instagram_accounts` | Followed accounts, their schedule and status |
| `phoenix_kit_instagram_posts` | One row per post and account: photo, video or carousel |
| `phoenix_kit_instagram_media` | One row per stored picture, video or carousel frame, pointing at storage files |
| `phoenix_kit_instagram_fetches` | Every visit, with its result and the API calls it used |
| `phoenix_kit_instagram_account_stats` | Follower, following and post counts, one row per account a day |

After upgrading from 0.1 (no folders), `PhoenixKitInstagram.Importer.refile(account)` files an
account's existing media.

The module owns its migrations (`PhoenixKitInstagram.Migrations`), which
`mix phoenix_kit.update` runs.

## Licence

MIT
