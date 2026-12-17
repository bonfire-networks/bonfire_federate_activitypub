defmodule Bonfire.Federate.ActivityPub.ImportLinkFediverseTest do
  @moduledoc "A link pasted in the import settings with no type that is a fediverse account or post (a page that points at its ActivityPub object) isn't imported: the page says what it is and offers to follow it or open it."
  use Bonfire.Federate.ActivityPub.ConnCase, async: false

  @moduletag :federation
  @moduletag :ui
  import Tesla.Mock

  # the upload form, the only multipart one on the page
  @import_form "form[enctype='multipart/form-data']"

  @actor "https://mocked.local/users/karen"
  @profile_page "https://mocked.local/@karen"
  @post_id "https://mocked.local/objects/an-article-page"
  @post_page "https://mocked.local/@karen/an-article"

  setup do
    post = %{
      "@context" => "https://www.w3.org/ns/activitystreams",
      "id" => @post_id,
      "type" => "Page",
      "actor" => @actor,
      "attributedTo" => @actor,
      "name" => "An article",
      "url" => @post_page,
      "to" => ["https://www.w3.org/ns/activitystreams#Public"]
    }

    # as a Mastodon-like server's pages say what they are in `og:type`
    page = fn href, og_type ->
      %Tesla.Env{
        status: 200,
        headers: [{"content-type", "text/html; charset=utf-8"}],
        body:
          ~s(<html><head><title>Karen</title><meta content="#{og_type}" property="og:type"><link href="#{href}" rel="alternate" type="application/activity+json"></head><body>Karen</body></html>)
      }
    end

    mock_global(fn
      %{method: :get, url: @profile_page} -> page.(@actor, "profile")
      %{method: :get, url: @post_page} -> page.(@post_id, "article")
      %{method: :get, url: @actor} -> json(Simulate.actor_json(@actor))
      %{method: :get, url: @post_id} -> json(post)
      env -> apply(ActivityPub.Test.HttpRequestMock, :request, [env])
    end)

    account = fake_account!()
    me = fake_user!(account)
    {:ok, conn: conn(user: me, account: account), me: me}
  end

  defp paste(conn, link) do
    {:ok, view, _html} = live(conn, "/settings/user/import")
    view |> form(@import_form, %{"type" => "", "link" => link}) |> render_submit()
    # whatever else the page does after reading the link finishes too
    render_async(view)
    {view, render_async(view)}
  end

  # what pasting must not create: a local copy of the remote actor, or of its objects
  defp known_remote_things do
    {Bonfire.Common.Repo.aggregate(Bonfire.Data.Identity.Character, :count),
     Bonfire.Common.Repo.aggregate(ActivityPub.Object, :count)}
  end

  test "a profile page is a fediverse account, which pasting creates nothing for and which can be followed",
       %{conn: conn, me: me} do
    before = known_remote_things()
    {view, html} = paste(conn, @profile_page)

    assert html =~ "This is a fediverse account"
    refute html =~ "Nothing to import from this link"

    assert has_element?(
             view,
             "[data-role=fediverse_found] button[data-role=fediverse_follow]",
             "Follow"
           )

    assert known_remote_things() == before

    view |> element("[data-role=fediverse_follow]") |> render_click()

    assert {:ok, character} =
             Bonfire.Federate.ActivityPub.AdapterUtils.get_by_url_ap_id_or_username(@actor)

    # a remote account answers a follow with an accept, so until then it is requested
    assert Bonfire.Social.Graph.Follows.following?(me, character) or
             Bonfire.Social.Graph.Follows.requested?(me, character)
  end

  test "a post page is a fediverse post, which pasting creates nothing for and which can be opened",
       %{conn: conn} do
    before = known_remote_things()
    {view, html} = paste(conn, @post_page)

    assert html =~ "This is a fediverse post"
    refute html =~ "Nothing to import from this link"

    assert has_element?(
             view,
             "[data-role=fediverse_found] button[data-role=fediverse_open]",
             "Open"
           )

    refute has_element?(view, "[data-role=fediverse_follow]")
    assert known_remote_things() == before

    view |> element("[data-role=fediverse_open]") |> render_click()
    assert_redirect(view)
  end
end
