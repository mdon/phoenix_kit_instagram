defmodule PhoenixKitInstagram.Connection do
  @moduledoc """
  The provider connection: which Integrations connection holds the API key,
  and which provider module talks to it.

  The module adds "RapidAPI" to PhoenixKit's Integrations
  (`PhoenixKitInstagram.integration_providers/0`), so the key is entered once
  on the Integrations page and stored encrypted. The Settings page picks the
  connection.
  """

  alias PhoenixKit.Integrations
  alias PhoenixKitInstagram.Config

  @providers %{"rapidapi" => PhoenixKitInstagram.Providers.SocialApi4}

  @doc "The integration provider definition this module contributes."
  def integration_provider do
    %{
      key: "rapidapi",
      name: "RapidAPI",
      description:
        "API marketplace key, used for the Instagram scraper (Social API, social-api4)",
      icon: "hero-camera",
      auth_type: :api_key,
      oauth_config: nil,
      scopes: [:system],
      capabilities: [:instagram_scraping],
      validation: %{
        url: "https://social-api4.p.rapidapi.com/v1/info?username_or_id_or_url=instagram",
        method: :get,
        auth_header: "x-rapidapi-key",
        auth_prefix: "",
        extra_headers: [{"x-rapidapi-host", "social-api4.p.rapidapi.com"}]
      },
      setup_fields: [
        %{
          key: "api_key",
          label: "API key",
          type: :password,
          required: true,
          placeholder: "",
          help: "Your RapidAPI application key, subscribed to Social API (social-api4)",
          options: nil
        }
      ]
    }
  end

  @doc "The connections a site admin can pick on the Settings page: `[{label, uuid}]`."
  def choices do
    Integrations.connected_choices(:instagram_scraping, :system)
  rescue
    _ -> []
  end

  @doc """
  `{:ok, provider_module, credentials}` for the chosen connection, or
  `{:error, :no_connection}` when none is chosen or it is not usable.

  A host can replace the provider for tests or development with
  `config :phoenix_kit_instagram, provider: MyFakeProvider`.
  """
  def fetch do
    case Application.get_env(:phoenix_kit_instagram, :provider) do
      nil -> fetch_configured()
      module -> {:ok, module, %{}}
    end
  end

  defp fetch_configured do
    with uuid when is_binary(uuid) <- Config.connection_uuid(),
         {:ok, %{"provider" => provider} = data} <-
           Integrations.get_credentials(uuid, owner: :system),
         module when not is_nil(module) <- Map.get(@providers, provider),
         key when is_binary(key) and key != "" <- data["api_key"] do
      {:ok, module, data}
    else
      _ -> {:error, :no_connection}
    end
  end
end
