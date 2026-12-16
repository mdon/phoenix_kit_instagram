defmodule PhoenixKitInstagram.CrawlerTest do
  use ExUnit.Case, async: true

  alias PhoenixKitInstagram.Crawler
  alias PhoenixKitInstagram.Schemas.Account

  test "shortcode is read from post, reel and profile-scoped URLs" do
    assert Crawler.shortcode("https://www.instagram.com/p/CODE_1-a/") == "CODE_1-a"
    assert Crawler.shortcode("https://instagram.com/reel/RCODE/?igsh=x") == "RCODE"
    assert Crawler.shortcode("https://www.instagram.com/someone/p/ABC/") == "ABC"
    assert Crawler.shortcode(" ABC ") == "ABC"
  end

  test "usernames are normalised from handles and profile URLs" do
    assert Account.normalize_username("@Some.One") == "some.one"
    assert Account.normalize_username("https://www.instagram.com/some_one/") == "some_one"
  end
end
