defmodule PhoenixKitInstagram.Providers.SocialApi4Test do
  use ExUnit.Case, async: true

  alias PhoenixKitInstagram.Providers.SocialApi4

  @conn %{"api_key" => "test-key"}

  defp fixture(name),
    do: "test/fixtures/social_api4/#{name}.json" |> File.read!() |> Jason.decode!()

  defp stub(fun), do: Req.Test.stub(SocialApi4, fun)

  test "fetch_posts normalises photos, videos and carousels like production" do
    stub(fn conn ->
      assert conn.request_path == "/v1.2/posts"
      assert conn.query_params == %{"username_or_id_or_url" => "111"}
      assert Plug.Conn.get_req_header(conn, "x-rapidapi-key") == ["test-key"]
      assert Plug.Conn.get_req_header(conn, "x-rapidapi-host") == ["social-api4.p.rapidapi.com"]
      Req.Test.json(conn, fixture("posts"))
    end)

    assert {:ok, %{posts: [photo, video, carousel], next_cursor: "NEXT-PAGE-TOKEN"}, 1} =
             SocialApi4.fetch_posts(@conn, "111", nil)

    assert %{kind: :photo, shortcode: "PHOTO01", caption: "A photo caption", frames_expected: 1} =
             photo

    assert [%{kind: :photo, url: "https://scontent.example.cdninstagram.com/v/photo1_n.jpg"} = f] =
             photo.frames

    assert f.alt_text =~ "window"
    assert photo.taken_at == DateTime.from_unix!(1_765_800_000)

    assert %{kind: :video, caption: nil} = video

    assert [
             %{
               kind: :video,
               url: "https://scontent.example.cdninstagram.com/o1/v/reel1.mp4",
               poster_url: poster
             }
           ] = video.frames

    assert poster =~ "reel1_n.jpg"

    assert %{kind: :carousel, frames_expected: 3, taken_at: taken} = carousel
    assert taken == DateTime.from_unix!(1_765_600_000)

    assert [
             %{kind: :photo},
             %{kind: :video, caption: "Its own caption"},
             %{kind: :photo, caption: nil}
           ] = carousel.frames
  end

  test "the next page passes the pagination token" do
    stub(fn conn ->
      assert conn.query_params["pagination_token"] == "TOKEN"
      Req.Test.json(conn, %{"data" => %{"items" => []}})
    end)

    assert {:ok, %{posts: [], next_cursor: nil}, 1} =
             SocialApi4.fetch_posts(@conn, "111", "TOKEN")
  end

  test "fetch_profile prefers the HD picture" do
    stub(fn conn -> Req.Test.json(conn, fixture("info")) end)

    assert {:ok, profile, 1} = SocialApi4.fetch_profile(@conn, "example.artist")
    assert profile.instagram_id == "111"
    assert profile.profile_pic_url =~ "pic_hd"
    assert profile.profile_pic_id == "999_111"
  end

  test "fetch_post answers the post and its author" do
    stub(fn conn ->
      assert conn.query_params == %{"code_or_id_or_url" => "PHOTO01"}
      Req.Test.json(conn, fixture("post_info"))
    end)

    assert {:ok, %{kind: :photo, shortcode: "PHOTO01"}, %{username: "example.artist"}, 1} =
             SocialApi4.fetch_post(@conn, "PHOTO01")
  end

  test "errors are reported with the calls they cost" do
    stub(fn conn -> conn |> Plug.Conn.put_status(403) |> Req.Test.json(%{"message" => "no"}) end)
    assert {:error, :unauthorized, 1} = SocialApi4.fetch_profile(@conn, "x")

    # A rate limit is retried once: two requests, both counted.
    stub(fn conn -> conn |> Plug.Conn.put_status(429) |> Req.Test.json(%{}) end)
    assert {:error, :rate_limited, 2} = SocialApi4.fetch_posts(@conn, "1", nil)

    stub(fn conn -> Req.Test.json(conn, %{"detail" => "User not found"}) end)
    assert {:error, :not_found, 1} = SocialApi4.fetch_profile(@conn, "x")

    stub(fn conn -> Req.Test.json(conn, %{"detail" => "Something else went wrong"}) end)

    assert {:error, {:provider, "Something else went wrong"}, 1} =
             SocialApi4.fetch_profile(@conn, "x")

    stub(fn conn -> conn |> Plug.Conn.put_status(404) |> Req.Test.json(%{}) end)
    assert {:error, :not_found, 1} = SocialApi4.fetch_posts(@conn, "1", nil)
  end

  test "profile details, engagement, location and people are read when present" do
    stub(fn conn -> Req.Test.json(conn, fixture("info")) end)
    {:ok, profile, 1} = SocialApi4.fetch_profile(@conn, "example.artist")
    assert profile.follower_count == 12_345
    assert profile.following_count == 321
    assert profile.posts_count == 456
    assert profile.is_verified
    assert profile.biography == "Photographer. Paris / NYC"
    assert profile.external_url == "https://example.com"

    stub(fn conn -> Req.Test.json(conn, fixture("posts")) end)
    {:ok, %{posts: [photo, video, carousel]}, 1} = SocialApi4.fetch_posts(@conn, "111", nil)
    assert photo.like_count == 1200
    assert photo.comment_count == 34
    assert photo.location_name == "Paris, France"
    assert photo.location_lat == 48.8566
    assert photo.tagged == ["model.one", "stylist.two"]
    assert photo.coauthors == ["brand.official"]
    assert photo.raw["code"] == "PHOTO01"
    assert video.view_count == 98_000
    assert video.tagged == nil
    # a carousel gathers the people tagged on its frames
    assert carousel.tagged == ["frame.person"]
  end
end
