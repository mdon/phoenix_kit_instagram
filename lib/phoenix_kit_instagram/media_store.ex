defmodule PhoenixKitInstagram.MediaStore do
  @moduledoc """
  Where the module's files go: one PhoenixKit storage library, "Instagram"
  (slug `phoenix-kit-instagram`). Its storage profile decides where the bytes
  live (local disk, Hetzner, S3 …), so moving storage later is a setting under
  Settings → Media, not a change here.

  It is an ordinary system library, not a hidden one: core serves every file
  of a hidden library as private (expiring links, never a CDN), and these
  pictures are shown on public pages.
  """

  alias PhoenixKit.Modules.Storage
  alias PhoenixKit.Modules.Storage.Libraries
  alias PhoenixKitInstagram.Config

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
    with {:ok, library} <- library(),
         uploader when is_binary(uploader) <- Config.uploader_uuid() || {:error, :no_uploader} do
      opts =
        [
          user_uuid: uploader,
          library_uuid: library.uuid,
          filename: filename
        ] ++ kind_opts(kind)

      store_once(url, opts, 1)
    end
  end

  def store(_url, _kind, _filename), do: {:error, :no_url}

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
    do: [allowed_types: ["video/"], max_bytes: Config.max_video_bytes(), timeout: 300_000]

  defp kind_opts(_photo), do: [allowed_types: ["image/"], max_bytes: 50_000_000, timeout: 60_000]

  @doc """
  Deletes stored files through storage, but only those no media row and no
  account picture still points at. Storage keeps one file for identical bytes,
  so two accounts (a repost, the same avatar) can share one; call this after
  the rows that pointed at the files are gone.
  """
  def delete(file_uuids) do
    candidates = file_uuids |> Enum.reject(&is_nil/1) |> Enum.map(&to_string/1) |> Enum.uniq()

    in_use = still_used(candidates)

    candidates
    |> Enum.reject(&MapSet.member?(in_use, &1))
    |> Enum.each(&Storage.delete_file_completely/1)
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
