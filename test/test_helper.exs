# Unit tests only: no database. The provider is exercised through Req.Test.
Application.put_env(:phoenix_kit_instagram, :req_options,
  plug: {Req.Test, PhoenixKitInstagram.Providers.SocialApi4}
)

ExUnit.start()
