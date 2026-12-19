defmodule PhoenixKitInstagram do
  @moduledoc """
  Instagram importer for PhoenixKit. **Not an official BeamLabEU module.**

  Follows public Instagram accounts and copies their new posts (photos, videos,
  carousels, with captions and alt text) into a PhoenixKit storage library,
  once a day per account. It knows nothing about the site's own records: the
  site follows accounts with `PhoenixKitInstagram.Accounts.track/2` and listens
  for `PhoenixKitInstagram.Events`.

  Data comes from a scraping API through `PhoenixKitInstagram.Provider`; the
  first adapter is RapidAPI's Social API (`social-api4`), whose key is stored
  in PhoenixKit's Integrations.

  ## For the host application

      PhoenixKitInstagram.Accounts.track("someone", owner_ref: "artist:" <> uuid)
      PhoenixKitInstagram.Events.subscribe()
      # receives {:instagram_new_media, %{account_uuid: …, media_uuids: […]}}
  """

  use PhoenixKit.Module

  import Ecto.Query, only: [dynamic: 2]

  alias PhoenixKit.Dashboard.Tab
  alias PhoenixKit.Settings
  alias PhoenixKitInstagram.{Config, Connection}

  @version Mix.Project.config()[:version]

  @impl PhoenixKit.Module
  def module_key, do: Config.module_key()

  @impl PhoenixKit.Module
  def module_name, do: "Instagram"

  @impl PhoenixKit.Module
  def enabled? do
    Config.enabled?()
  rescue
    _ -> false
  catch
    :exit, _ -> false
  end

  @impl PhoenixKit.Module
  def enable_system do
    result = Settings.update_boolean_setting_with_module("instagram_enabled", true, module_key())
    # The storage library is made now rather than at the first fetch.
    _ = PhoenixKitInstagram.MediaStore.library()
    result
  end

  @impl PhoenixKit.Module
  def disable_system,
    do: Settings.update_boolean_setting_with_module("instagram_enabled", false, module_key())

  @impl PhoenixKit.Module
  def version, do: @version

  @impl PhoenixKit.Module
  def migration_module, do: PhoenixKitInstagram.Migrations

  @impl PhoenixKit.Module
  def permission_metadata do
    %{
      key: module_key(),
      label: "Instagram",
      icon: "hero-camera",
      description: "Followed Instagram accounts and the posts copied from them",
      sub_permissions: [
        %{
          key: "manage",
          label: "Manage Instagram",
          description:
            "Add and remove accounts, switch the crawler on and off, change its settings"
        }
      ]
    }
  end

  @impl PhoenixKit.Module
  def admin_tabs do
    [
      %Tab{
        id: :admin_instagram,
        label: "Instagram",
        icon: "hero-camera",
        path: "instagram",
        priority: 660,
        level: :admin,
        permission: module_key(),
        match: :prefix,
        group: :admin_modules,
        subtab_display: :when_active,
        highlight_with_subtabs: false,
        live_view: {PhoenixKitInstagram.Web.AccountsLive, :index}
      },
      %Tab{
        id: :admin_instagram_accounts,
        label: "Accounts",
        icon: "hero-user-group",
        path: "instagram",
        priority: 661,
        level: :admin,
        permission: module_key(),
        match: {:regex, ~r{^/admin/instagram(/accounts(/.*)?)?$}},
        parent: :admin_instagram,
        live_view: {PhoenixKitInstagram.Web.AccountsLive, :index}
      },
      %Tab{
        id: :admin_instagram_account,
        label: "Account",
        path: "instagram/accounts/:uuid",
        level: :admin,
        permission: module_key(),
        parent: :admin_instagram_accounts,
        visible: false,
        live_view: {PhoenixKitInstagram.Web.AccountLive, :show}
      },
      %Tab{
        id: :admin_instagram_status,
        label: "Status",
        icon: "hero-chart-bar",
        path: "instagram/status",
        priority: 662,
        level: :admin,
        permission: module_key(),
        parent: :admin_instagram,
        live_view: {PhoenixKitInstagram.Web.StatusLive, :index}
      }
    ]
  end

  @impl PhoenixKit.Module
  def settings_tabs do
    [
      %Tab{
        id: :admin_settings_instagram,
        label: "Instagram",
        icon: "hero-camera",
        path: "instagram",
        priority: 660,
        level: :admin,
        permission: module_key(),
        parent: :admin_settings,
        live_view: {PhoenixKitInstagram.Web.SettingsLive, :index}
      }
    ]
  end

  @impl PhoenixKit.Module
  def oban_queues, do: [instagram: 3]

  # Every 5 minutes, 10 accounts at a time: production's pace (~2,900 visits a day).
  @impl PhoenixKit.Module
  def oban_crons,
    do: [
      {"*/5 * * * *", PhoenixKitInstagram.Workers.Scheduler},
      {"17 3 * * *", PhoenixKitInstagram.Workers.Pruner}
    ]

  @impl PhoenixKit.Module
  def integration_providers, do: [Connection.integration_provider()]

  @impl PhoenixKit.Module
  def css_sources, do: [:phoenix_kit_instagram]

  @doc "Nodes for PhoenixKit Automation: see `PhoenixKitInstagram.AutomationNodes`."
  def automation_nodes, do: PhoenixKitInstagram.AutomationNodes.nodes()

  # The storage orphan check must never take a file these tables point at.
  @impl PhoenixKit.Module
  def file_references do
    [
      {"phoenix_kit_instagram_media",
       dynamic(
         [f],
         fragment(
           "NOT EXISTS (SELECT 1 FROM phoenix_kit_instagram_media m WHERE m.file_uuid = ? OR m.poster_file_uuid = ?)",
           f.uuid,
           f.uuid
         )
       )},
      {"phoenix_kit_instagram_accounts",
       dynamic(
         [f],
         fragment(
           "NOT EXISTS (SELECT 1 FROM phoenix_kit_instagram_accounts a WHERE a.profile_picture_file_uuid = ?)",
           f.uuid
         )
       )}
    ]
  end
end
