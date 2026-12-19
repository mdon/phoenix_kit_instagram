defmodule PhoenixKitInstagram.MediaStore do
  @moduledoc """
  Where the module's files go: one PhoenixKit storage library, "Instagram"
  (slug `phoenix-kit-instagram`). Its storage profile decides where the bytes
  live (local disk, Hetzner, S3 …), so moving storage later is a setting under
  Settings → Media, not a change here.

  It is an ordinary system library, not a hidden one: core serves every file
  of a hidden library as private (expiring links, never a CDN), and these
  pictures are shown on public pages.

  Each account has a folder in it ("@username"), and each stored file gets a
  title, alt text and description in PhoenixKit's own fields (the site's
  primary language), so the media browser, pickers and galleries show them.
  A file whose bytes another account already stored keeps its home folder and
  gets a link (shortcut) in this account's folder; text staff have written is
  never overwritten.
  """

  require Logger
  import Ecto.Query

  alias PhoenixKit.Modules.Storage
  alias PhoenixKit.Modules.Storage.Libraries
  alias PhoenixKitInstagram.Config
  alias PhoenixKitInstagram.Schemas.Account

  @slug "phoenix-kit-instagram"

  def library_slug, do: @slug

  @doc "The library, created the first time it is needed."
  def library do
    case Libraries.get_system_library_by_slug(@slug) do
      nil ->
        case Libraries.create_system_library(%{"name" => "Instagram", "slug" => @slug}) do
          {:ok, library} -> {:ok, library}
          # Created by a concurrent job meanwhile.
          {:error, _} = error -> retry_lookup(error)
        end

      library ->
        {:ok, library}
    end
  end

  defp retry_lookup(error) do
    case Libraries.get_system_library_by_slug(@slug) do
      nil -> error
      library -> {:ok, library}
    end
  end

  @doc """
  Downloads `url` into the library. `kind` is `:photo` or `:video`.
  Answers `{:ok, file_uuid}` (also when the same bytes were stored before).
  """
  def store(url, kind, filename) when is_binary(url) and url != "" do
    with :ok <- check_host(url),
         {:ok, library} <- library(),
         uploader when is_binary(uploader) <- Config.uploader_uuid() || {:error, :no_uploader} do
      opts =
        [
          user_uuid: uploader,
          library_uuid: library.uuid,
          filename: filename,
          # The allowed hosts are checked on the address given; a redirect
          # could lead anywhere public, so none is followed unless any host
          # is allowed.
          max_redirects: if(media_hosts() == :any, do: 3, else: 0)
        ] ++ kind_opts(kind)

      store_once(url, opts, 1)
    end
  end

  def store(_url, _kind, _filename), do: {:error, :no_url}

  @doc """
  Whether files may be downloaded from `url`'s host. The list is the
  `:media_hosts` app setting: host suffixes, default Instagram's and
  Facebook's CDNs (`cdninstagram.com`, `fbcdn.net`). `:any` allows every
  public host (a provider that proxies media through its own domain).
  Core's download already refuses private and local addresses either way.
  """
  def check_host(url) do
    case media_hosts() do
      :any ->
        :ok

      suffixes ->
        host = (URI.parse(url).host || "") |> String.downcase()

        if Enum.any?(suffixes, &(host == &1 or String.ends_with?(host, "." <> &1))),
          do: :ok,
          else: {:error, {:host_not_allowed, host}}
    end
  end

  defp media_hosts,
    do:
      Application.get_env(:phoenix_kit_instagram, :media_hosts, ["cdninstagram.com", "fbcdn.net"])

  @doc """
  Files a stored file under `account`: its folder (home, or a link when the
  file already lives elsewhere) and its text, when it has none yet.
  `details` holds `"title"`, `"alt"` and `"description"`. Never fails a
  visit: problems are logged.
  """
  def place(file_uuid, %Account{} = account, details) when is_binary(file_uuid) do
    with {:ok, folder_uuid} <- folder(account),
         %Storage.File{} = file <- Storage.get_file(file_uuid) do
      put_in_folder(file, folder_uuid)
      put_details(file, details)
    end

    :ok
  rescue
    e ->
      Logger.warning(
        "[instagram] filing #{file_uuid} for @#{account.username}: #{Exception.message(e)}"
      )

      :ok
  end

  def place(_file_uuid, _account, _details), do: :ok

  @doc "The account's folder in the library, created (or renamed) as needed."
  def folder(%Account{} = account) do
    name = "@" <> account.username
    repo = PhoenixKit.RepoHelper.repo()
    row = repo.one(from(a in Account, where: a.uuid == ^account.uuid, select: {a.folder_uuid}))

    # Removed meanwhile (during its visit): no folder is made for it.
    with {stored} <- row || {:error, :account_gone},
         {:ok, library} <- library() do
      case stored && Storage.get_folder(stored) do
        %{trashed_at: nil} = folder ->
          if folder.name != name, do: Storage.update_folder(folder, %{name: name})
          {:ok, folder.uuid}

        _ ->
          with {:ok, folder} <- find_or_create_folder(name, library.uuid) do
            repo.update_all(from(a in Account, where: a.uuid == ^account.uuid),
              set: [folder_uuid: folder.uuid]
            )

            {:ok, folder.uuid}
          end
      end
    end
  end

  defp find_or_create_folder(name, library_uuid) do
    existing = fn ->
      Storage.list_folders(nil, nil, library_uuid: library_uuid) |> Enum.find(&(&1.name == name))
    end

    case existing.() do
      nil ->
        case Storage.create_folder(%{name: name, library_uuid: library_uuid}) do
          {:ok, folder} -> {:ok, folder}
          # Made by a concurrent visit meanwhile.
          error -> if f = existing.(), do: {:ok, f}, else: error
        end

      folder ->
        {:ok, folder}
    end
  end

  @doc "Removes an account's folder. Files still living in it move to the top level."
  def delete_folder(nil), do: :ok

  def delete_folder(folder_uuid) do
    case Storage.get_folder(folder_uuid) do
      nil -> :ok
      folder -> Storage.delete_folder(folder)
    end

    :ok
  end

  # Homed only if still homeless: two visits storing the same bytes at once
  # would otherwise move it from one account's folder to the other's. The
  # one that loses gets a link instead.
  defp put_in_folder(%{folder_uuid: nil} = file, folder_uuid) do
    {n, _} =
      PhoenixKit.RepoHelper.repo().update_all(
        from(f in Storage.File, where: f.uuid == ^file.uuid and is_nil(f.folder_uuid)),
        set: [folder_uuid: folder_uuid, updated_at: DateTime.utc_now()]
      )

    if n == 0 do
      Storage.create_folder_link(folder_uuid, file.uuid)
    else
      # A folder holds a file once: as its home or by a link, never both.
      PhoenixKit.RepoHelper.repo().delete_all(
        from(l in Storage.FolderLink,
          where: l.folder_uuid == ^folder_uuid and l.file_uuid == ^file.uuid
        )
      )

      :ok
    end
  end

  defp put_in_folder(%{folder_uuid: folder_uuid}, folder_uuid), do: :ok

  # Lives in another account's folder (same bytes): a link here, once.
  defp put_in_folder(file, folder_uuid), do: Storage.create_folder_link(folder_uuid, file.uuid)

  defp put_details(%{data: data} = file, details) when data in [nil, %{}] do
    attrs =
      details
      |> Map.take(["title", "alt", "description"])
      |> Map.new(fn {k, v} -> {k, v |> to_string() |> String.slice(0, limit(k))} end)
      |> Enum.reject(fn {_, v} -> v == "" end)
      |> Map.new()

    if attrs != %{}, do: Storage.update_file_details(file, attrs)
  end

  defp put_details(_file, _details), do: :ok

  defp limit("alt"), do: 500
  defp limit("title"), do: 255
  defp limit(_), do: 2000

  # Storage looks for an existing copy of the same bytes before inserting, but
  # two visits storing the same file at once (a repost, a shared avatar) can
  # both miss it; the second insert then trips the unique checksum index. One
  # retry finds the copy the other visit stored.
  defp store_once(url, opts, tries_left) do
    case Storage.store_from_url(url, opts) do
      {:ok, file} -> {:ok, file.uuid}
      {:ok, file, _status} -> {:ok, file.uuid}
      {:error, reason} -> {:error, reason}
    end
  rescue
    e in Ecto.ConstraintError ->
      if tries_left > 0,
        do: store_once(url, opts, tries_left - 1),
        else: {:error, {:storage, e.constraint}}
  end

  defp kind_opts(:video),
    do: [
      allowed_types: ["video/mp4", "video/quicktime", "video/webm"],
      max_bytes: Config.max_video_bytes(),
      timeout: 300_000
    ]

  # Raster images only: an SVG can carry script.
  defp kind_opts(_photo),
    do: [
      allowed_types: [
        "image/jpeg",
        "image/png",
        "image/webp",
        "image/gif",
        "image/heic",
        "image/avif"
      ],
      max_bytes: 50_000_000,
      timeout: 60_000
    ]

  @doc """
  Lets go of stored files once the rows that pointed at them are gone.
  Storage keeps one file for identical bytes, so two accounts (a repost, the
  same avatar) can share one, and other modules or the host app can use an
  Instagram file too (THE BANK on theagents.club). So nothing is deleted
  here: files no Instagram row points at any more are handed to core's
  orphan cleanup, which after a minute moves each to the trash only if
  nothing at all references it then (every module's `file_references/0`).
  That minute also covers a visit that stored the same bytes a moment ago and
  is about to write its row. From the trash a file can be restored until
  core's daily prune. Answers the number of files handed over.
  """
  def delete(file_uuids) do
    candidates = file_uuids |> Enum.reject(&is_nil/1) |> Enum.map(&to_string/1) |> Enum.uniq()
    in_use = still_used(candidates)
    free = Enum.reject(candidates, &MapSet.member?(in_use, &1))

    if free != [], do: Storage.queue_file_cleanup(free)
    length(free)
  end

  defp still_used([]), do: MapSet.new()

  defp still_used(uuids) do
    import Ecto.Query

    repo = PhoenixKit.RepoHelper.repo()

    media =
      from(m in PhoenixKitInstagram.Schemas.Media,
        where:
          m.file_uuid in type(^uuids, {:array, UUIDv7}) or
            m.poster_file_uuid in type(^uuids, {:array, UUIDv7}),
        select: [m.file_uuid, m.poster_file_uuid]
      )
      |> repo.all()
      |> List.flatten()

    pictures =
      from(a in PhoenixKitInstagram.Schemas.Account,
        where: a.profile_picture_file_uuid in type(^uuids, {:array, UUIDv7}),
        select: a.profile_picture_file_uuid
      )
      |> repo.all()

    (media ++ pictures) |> Enum.reject(&is_nil/1) |> Enum.map(&to_string/1) |> MapSet.new()
  end

  @doc "A URL for showing a stored file in the admin."
  def url(nil, _variant), do: nil

  def url(file_uuid, variant) do
    PhoenixKit.Modules.Storage.URLSigner.signed_url(to_string(file_uuid), variant)
  rescue
    _ -> nil
  end
end
