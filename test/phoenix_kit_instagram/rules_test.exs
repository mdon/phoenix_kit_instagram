defmodule PhoenixKitInstagram.RulesTest do
  @moduledoc "Pure rules found in the panel review (2026-12-19). No database."
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest, only: [rendered_to_string: 1]

  alias PhoenixKitInstagram.Crawler
  alias PhoenixKitInstagram.Providers.SocialApi4
  alias PhoenixKitInstagram.Schemas.Account

  defp post(id, days_ago),
    do: %{instagram_id: id, taken_at: DateTime.add(DateTime.utc_now(), -days_ago * 86_400)}

  describe "reached_stored?/3 (where paging stops)" do
    setup do: %{newest: DateTime.add(DateTime.utc_now(), -5 * 86_400)}

    test "a stored pinned post at the top does not stop it", %{newest: newest} do
      page = [post("pinned", 300), post("n1", 1), post("n2", 2)]
      refute Crawler.reached_stored?(page, MapSet.new(["pinned"]), newest)
    end

    test "a page ending in a stored post stops it", %{newest: newest} do
      assert Crawler.reached_stored?([post("n1", 1), post("k", 6)], MapSet.new(["k"]), newest)
    end

    test "a page ending older than the newest stored post stops it", %{newest: newest} do
      assert Crawler.reached_stored?([post("n1", 1), post("x", 9)], MapSet.new(), newest)
    end

    test "filling a gap (no newest) stops only at a stored post" do
      refute Crawler.reached_stored?([post("a", 40), post("b", 41)], MapSet.new(), nil)
      assert Crawler.reached_stored?([post("a", 40), post("b", 41)], MapSet.new(["b"]), nil)
    end

    test "a page with only a stored pinned post goes on" do
      page = [Map.put(post("pinned", 300), :pinned, true)]
      refute Crawler.reached_stored?(page, MapSet.new(["pinned"]), DateTime.utc_now())
    end

    test "a pinned post last on the page is passed over" do
      page = [post("n1", 1), Map.put(post("old", 300), :pinned, true)]
      refute Crawler.reached_stored?(page, MapSet.new(["old"]), post("x", 5).taken_at)
    end

    test "a page that parsed to nothing goes on" do
      refute Crawler.reached_stored?([], MapSet.new(), DateTime.utc_now())
    end
  end

  describe "usernames" do
    test "a shared profile link keeps only the name" do
      assert Account.normalize_username("https://www.instagram.com/Some.Name/?igsh=abc") ==
               "some.name"

      assert Account.normalize_username("instagram.com/x_y#top") == "x_y"
      assert Account.normalize_username("@Name") == "name"
      assert Account.valid_username?("https://instagram.com/ok.name/?hl=en")
      refute Account.valid_username?("bad name!")
    end

    test "profile_username/1 tells a profile link from a post link" do
      assert Crawler.profile_username("https://www.instagram.com/someone/?hl=en") == "someone"
      assert Crawler.profile_username("https://www.instagram.com/p/CODE/") == nil
    end
  end

  describe "provider errors" do
    test "only a plain missing user counts as not found" do
      assert SocialApi4.provider_error("User not found") == :not_found
      assert SocialApi4.provider_error("This account does not exist") == :not_found
      assert {:provider, _} = SocialApi4.provider_error("User not authorized")
      assert {:provider, _} = SocialApi4.provider_error("user not allowed to view")
    end
  end

  describe "feed items" do
    test "other product types are read by media_type" do
      item = %{"media_type" => 2, "id" => "1", "code" => "TV1", "video_url" => "https://x/v.mp4"}
      assert [%{kind: :video, shortcode: "TV1"}] = SocialApi4.feed_item(item)
      assert SocialApi4.feed_item(%{"media_type" => 99}) == []
    end

    test "a carousel counts the frames it sent" do
      item = %{
        "product_type" => "carousel_container",
        "id" => "9",
        "code" => "C9",
        "carousel_media_count" => 10,
        "carousel_media" => [
          %{
            "id" => "9_1",
            "image_versions2" => %{"candidates" => [%{"url" => "https://x/1.jpg"}]}
          },
          %{
            "id" => "9_2",
            "image_versions2" => %{"candidates" => [%{"url" => "https://x/2.jpg"}]}
          }
        ]
      }

      assert [%{kind: :carousel, frames_expected: 2, frames: [f1, f2]}] =
               SocialApi4.feed_item(item)

      # Instagram's own candidate list when there is no thumbnail_url.
      assert f1.url == "https://x/1.jpg" and f2.url == "https://x/2.jpg"
    end

    test "a story is not a post" do
      assert SocialApi4.feed_item(%{"product_type" => "story", "media_type" => 1, "id" => "s"}) ==
               []
    end

    test "tags left out are nil (kept), tags sent empty are [] (removed)" do
      base = %{"product_type" => "feed", "media_type" => 1, "id" => "1", "code" => "P1"}
      assert [%{tagged: nil, coauthors: nil}] = SocialApi4.feed_item(base)

      assert [%{tagged: [], coauthors: []}] =
               SocialApi4.feed_item(
                 Map.merge(base, %{"usertags" => %{"in" => []}, "coauthor_producers" => []})
               )
    end

    test "pinned posts are marked" do
      item = %{"media_type" => 1, "id" => "1", "timeline_pinned_user_ids" => [42]}
      assert [%{pinned: true}] = SocialApi4.feed_item(item)
      assert [%{pinned: false}] = SocialApi4.feed_item(%{"media_type" => 1, "id" => "2"})
    end
  end

  describe "the feed component" do
    test "renders with the default link, with and without a permalink" do
      entry = %{
        thumb_url: "https://x/t.jpg",
        url: "https://x/o.jpg",
        alt: nil,
        kind: :photo,
        permalink: "https://www.instagram.com/p/A/"
      }

      html =
        rendered_to_string(
          PhoenixKitInstagram.Web.Components.feed(%{
            entries: [entry, %{entry | permalink: nil}],
            link: :instagram,
            columns: "grid-cols-3",
            class: nil,
            empty: nil,
            __changed__: nil
          })
        )

      assert html =~ ~s(href="https://www.instagram.com/p/A/")
      assert length(String.split(html, "<img")) == 3
    end
  end
end
