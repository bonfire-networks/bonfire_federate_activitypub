defmodule Bonfire.Federate.ActivityPub.GroupIncomingEditTest do
  @moduledoc """
  A remote group relays an edit: the author of a post it announced sends an `Update`, and the group announces that `Update` to its followers, as `Announce{Update}`. We follow the group, so that is how the edit reaches us.

  The edit must be applied when the author sent it, and must not be when someone else did, whoever relays it. The group's `Announce` says the group passed it on, not that its sender may edit the post.

  Built on the Lemmy captures (`announce_create_page_text.json`), the same way `threadiverse_interop_test.exs` receives a relayed `Create`.
  """
  use Bonfire.Federate.ActivityPub.DataCase, async: false
  @moduletag :federation

  import Tesla.Mock
  import Bonfire.Federate.ActivityPub.Test.ThreadiverseFixtures

  @community "https://lemmy.local/c/technology"
  @lemmy %{
    name: "Lemmy",
    dir: "lemmy",
    id: @community,
    actor: "community_actor.json",
    announces: ["announce_create_page_text.json"]
  }
  # the only captured Lemmy comment (a `Note` replying to the post in `announce_create_page_nsfw.json`) is in this community
  @lemmy_comments %{
    name: "Lemmy",
    dir: "lemmy",
    id: "https://lemmy.local/c/nsfw_art",
    actor: "community_actor_nsfw.json",
    announces: ["announce_create_page_nsfw.json", "announce_create_note_nsfw.json"]
  }
  # someone on the same instance who did not write the post
  @stranger "https://lemmy.local/u/mallory"
  @public "https://www.w3.org/ns/activitystreams#Public"

  setup do
    served =
      Map.new(served_for([@lemmy, @lemmy_comments]) ++ [{@stranger, author_actor(@stranger)}])

    mock(fn
      %{method: :get, url: url} ->
        case served[url] do
          nil -> %Tesla.Env{status: 404, body: ""}
          body -> json(body)
        end

      %{method: :post} ->
        %Tesla.Env{status: 202, body: ""}
    end)

    announce = fixture("lemmy", "announce_create_page_text.json")
    create = announce["object"]
    page = create["object"]

    # the post as the group first announced it
    receive_announce(announce)
    original = html_body(page["id"])
    assert is_binary(original), "control: the announced post should be stored with a body"

    {:ok, page: page, author: create["actor"], original: original}
  end

  test "an edit by the post's author, relayed by the group, is applied", %{
    page: page,
    author: author,
    original: original
  } do
    assert {:ok, _} =
             relayed_update(page, author, "<p>The body, edited by its author</p>")
             |> ActivityPub.Federator.Transformer.handle_incoming()

    refute html_body(page["id"]) == original
    assert html_body(page["id"]) =~ "edited by its author"
  end

  test "an edit by someone other than the author, relayed by the group, is not applied", %{
    page: page,
    author: author,
    original: original
  } do
    # the group relays it all the same: this is what a hostile or confused sender gets out of a group that only passes things on
    ActivityPub.Federator.Transformer.handle_incoming(
      relayed_update(page, @stranger, "<p>Hijacked by a stranger</p>")
    )

    assert html_body(page["id"]) == original

    # control: the same relay does apply the author's own edit afterwards
    assert {:ok, _} =
             relayed_update(page, author, "<p>The body, edited by its author</p>")
             |> ActivityPub.Federator.Transformer.handle_incoming()

    assert html_body(page["id"]) =~ "edited by its author"
  end

  test "an edit whose Mention names an unknown character by a URL tags that URL as a link", %{
    page: page,
    author: author
  } do
    url = "https://pages.example.test/page/#{System.unique_integer([:positive])}"

    update =
      relayed_update(page, author, "<p>The body, edited by its author</p>")
      |> update_in(["object", "object"], fn object ->
        Map.put(object, "tag", [%{"type" => "Mention", "name" => url}])
      end)

    assert {:ok, _} = ActivityPub.Federator.Transformer.handle_incoming(update)

    tags =
      announced_post!("Lemmy", page["id"])
      |> Bonfire.Common.Config.repo().preload(:tags)
      |> Map.get(:tags)

    media_ids = Enum.map(tags, & &1.id)
    assert {:ok, %{id: media_id, path: ^url}} = Bonfire.Files.Media.get_by_path(url)
    assert media_id in media_ids
  end

  describe "a comment (a `Note` with `inReplyTo` on the thread)" do
    setup do
      [page_file, note_file] = @lemmy_comments.announces
      receive_announce(fixture(@lemmy_comments.dir, page_file))

      announce = fixture(@lemmy_comments.dir, note_file)
      create = announce["object"]
      note = create["object"]
      assert is_binary(note["inReplyTo"]), "control: the fixture is a reply"

      receive_announce(announce)
      original = html_body(note["id"])
      assert is_binary(original), "control: the announced comment should be stored with a body"

      {:ok, note: note, author: create["actor"], original: original}
    end

    test "an edit of a comment by its author, relayed by the group, is applied", %{
      note: note,
      author: author,
      original: original
    } do
      assert {:ok, _} =
               relayed_update(
                 note,
                 author,
                 "<p>The comment, edited by its author</p>",
                 @lemmy_comments.id
               )
               |> ActivityPub.Federator.Transformer.handle_incoming()

      refute html_body(note["id"]) == original
      assert html_body(note["id"]) =~ "edited by its author"
    end

    test "an edit of a comment by someone other than its author is not applied", %{
      note: note,
      author: author,
      original: original
    } do
      ActivityPub.Federator.Transformer.handle_incoming(
        relayed_update(note, @stranger, "<p>Hijacked by a stranger</p>", @lemmy_comments.id)
      )

      assert html_body(note["id"]) == original

      # control: the same relay does apply the author's own edit afterwards
      assert {:ok, _} =
               relayed_update(
                 note,
                 author,
                 "<p>The comment, edited by its author</p>",
                 @lemmy_comments.id
               )
               |> ActivityPub.Federator.Transformer.handle_incoming()

      assert html_body(note["id"]) =~ "edited by its author"
    end
  end

  # the group's `Announce` of an `Update` that `actor` sent for the post `page`
  defp relayed_update(page, actor, new_body, community \\ @community) do
    unique = System.unique_integer([:positive])

    update = %{
      "@context" => "https://www.w3.org/ns/activitystreams",
      "id" => "#{page["id"]}/update/#{unique}",
      "type" => "Update",
      "actor" => actor,
      "to" => [@public, "#{community}/followers"],
      "audience" => community,
      "object" => Map.merge(page, %{"content" => new_body, "attributedTo" => actor})
    }

    %{
      "@context" => "https://www.w3.org/ns/activitystreams",
      "id" => "#{community}/activities/announce/#{unique}",
      "type" => "Announce",
      "actor" => community,
      "to" => [@public],
      "cc" => ["#{community}/followers"],
      "object" => update
    }
  end

  defp html_body(object_id) do
    announced_post!("Lemmy", object_id).post_content.html_body
  end
end
