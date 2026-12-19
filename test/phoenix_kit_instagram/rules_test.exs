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
          %{"id" => "9_1", "image_versions2" => %{"candidates" => [%{"url" => "https://x/1.jpg"}]}},
          %{"id" => "9_2", "image_versions2" => %{"candidates" => [%{"url" => "https://x/2.jpg"}]}}
        ]
      }

      assert [%{kind: :carousel, frames_expected: 2, frames: [_, _]}] = SocialApi4.feed_item(item)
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
