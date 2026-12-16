defmodule PhoenixKitInstagram.Events do
  @moduledoc """
  What the module announces over PhoenixKit's PubSub, on topic
  `#{inspect("phoenix_kit_instagram")}`:

    * `{:instagram_new_media, %{account_uuid:, username:, owner_ref:, media_uuids:}}`
      after a visit or a fetched post stored something new — for the host
      application (theagents.club refreshes a profile's latest posts and offers
      the new ones to staff);
    * `{:instagram_account_changed, account_uuid}` — any change to an account,
      so open admin pages refresh.
  """

  alias PhoenixKit.PubSubHelper

  @topic "phoenix_kit_instagram"

  def topic, do: @topic
  def subscribe, do: PubSubHelper.subscribe(@topic)

  def new_media(_account, []), do: :ok

  def new_media(account, media_uuids) do
    PubSubHelper.broadcast(
      @topic,
      {:instagram_new_media,
       %{
         account_uuid: account.uuid,
         username: account.username,
         owner_ref: account.owner_ref,
         media_uuids: media_uuids
       }}
    )
  end

  def account_changed(account),
    do: PubSubHelper.broadcast(@topic, {:instagram_account_changed, account.uuid})
end
