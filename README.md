# PhoenixKitInstagram

An Instagram importer for [PhoenixKit](https://github.com/BeamLabEU/phoenix_kit).

It follows public Instagram accounts and copies their new posts into a PhoenixKit
storage library about once a day per account: photos, videos (with a poster image)
and carousels frame by frame, with captions and alt text.

> **Not an official BeamLabEU module.** Built for theagents.club and shared in case
> it is useful to someone else. Issues and pull requests are welcome.

## What it does

- Keeps a list of accounts with a schedule: every 5 minutes the next due accounts
  are visited (10 by default), each about every 24 hours.
- On each visit it reads the profile, then pages back through the newest posts until
  it meets one it already has (3 pages at most by default). Posts made while the
  crawler was stopped are caught up.
- A failing account backs off on its own (1×, 2×, 4×, 8×, then 16× the interval).
  After three failures in a row it is marked *failing*. It never stops the others.
- Daily API call budget, so a paid plan is never exceeded.
- Files go into one storage library, **Instagram**. Its storage profile decides where
  they live (local disk, Hetzner, S3, R2 …). Moving them later is a setting under
  Settings → Media, not a code change.
- Each account has a folder ("@username") in the library, and every file gets a title,
  alt text and description in PhoenixKit's own fields, so the media browser, pickers and
  galleries show them. A file another account already stored gets a shortcut in this
  account's folder. Text written by staff is never overwritten.
- Removing an account deletes its rows, its files and its folder. A file that another
  account still uses is kept.
- Admin pages:
  - **Instagram → Accounts:** search, add, fetch now, pause, resume, remove, and
    fetch a single post by URL.
  - **The account page:** its media, its visits and its last error.
  - **Instagram → Status:** on/off switch, today's numbers, 30-day chart.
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
# Follow an account; owner_ref is free text for the host (e.g. "artist:<uuid>").
PhoenixKitInstagram.Accounts.track("someone", owner_ref: "artist:" <> artist.uuid)

# Hear about new media.
PhoenixKitInstagram.Events.subscribe()
# => {:instagram_new_media, %{account_uuid: _, username: _, owner_ref: _, media_uuids: [...]}}

# An account's media, newest first.
PhoenixKitInstagram.Accounts.media(account.uuid, page)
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
| `phoenix_kit_instagram_posts` | One row per post: photo, video or carousel |
| `phoenix_kit_instagram_media` | One row per stored picture, video or carousel frame, pointing at storage files |
| `phoenix_kit_instagram_fetches` | Every visit, with its result and the API calls it used |

After upgrading from 0.1 (no folders), `PhoenixKitInstagram.Importer.refile(account)` files an
account's existing media.

The module owns its migrations (`PhoenixKitInstagram.Migrations`), which
`mix phoenix_kit.update` runs.

## Licence

MIT
