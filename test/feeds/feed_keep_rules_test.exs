defmodule Bonfire.Federate.ActivityPub.FeedKeepRulesTest do
  @moduledoc """
  The keep-rule feed filters (`exclude_interacted`, `exclude_threads`, `exclude_followed_by`, `exclude_created_by`, each taking `:local`, `:remote` or `:any`, and `visibility`), asked of remote posts: each leaves out what locals (or remotes) care about, or what is not in the asked bucket, and changes nothing when absent. Lives here because it needs the remote-author fixtures and AP mocks.
  """
  use Bonfire.Federate.ActivityPub.DataCase, async: false

  @moduletag :federation

  import Tesla.Mock
  import Ecto.Query

  alias ActivityPub.Federator.Transformer
  alias Bonfire.Social.FeedFilters
  alias Bonfire.Social.FeedLoader

  @karen "https://mocked.local/users/karen"
  @kip "https://mocked.local/users/kip"
  @public "https://www.w3.org/ns/activitystreams#Public"

  # a remote DM is written to its addressee's inbox only, never to a remote bucket, so `origin: :remote` (which reads the remote buckets when `feed_origin_strategy` is `:addressed`) cannot list it: the DM tests ask with no origin
  @any_origin %{origin: nil}

  setup do
    mock(fn
      %{method: :get, url: @karen} -> json(Simulate.actor_json(@karen))
      %{method: :get, url: @kip} -> json(Simulate.actor_json(@kip))
      %{method: :get} -> %Tesla.Env{status: 404, body: ""}
    end)

    account = fake_account!()
    admin = fake_admin!(account)
    local = fake_user!(account)

    # the test env pages by 2, and a test here holds 3 remote activities
    Process.put([:bonfire, :default_pagination_limit], 10)

    %{admin: admin, local: local, other: fake_user!(account)}
  end

  describe "the post's own creator does not count as someone else" do
    test "exclude_interacted :local ignores a local author's own like, boost and reply, and counts another local user's",
         ctx do
      own_liked = local_post(ctx.local)
      own_boosted = local_post(ctx.local)
      own_replied = local_post(ctx.local)
      liked_by_other = local_post(ctx.local)
      boosted_by_other = local_post(ctx.local)
      replied_by_other = local_post(ctx.local)

      assert {:ok, _} = Bonfire.Social.Likes.like(ctx.local, own_liked)
      assert {:ok, _} = Bonfire.Social.Boosts.boost(ctx.local, own_boosted)
      local_reply(ctx.local, own_replied)
      assert {:ok, _} = Bonfire.Social.Likes.like(ctx.other, liked_by_other)
      assert {:ok, _} = Bonfire.Social.Boosts.boost(ctx.other, boosted_by_other)
      local_reply(ctx.other, replied_by_other)

      ids = feed_ids(ctx.admin, Map.put(@any_origin, :exclude_interacted, :local))

      refute liked_by_other in ids
      refute boosted_by_other in ids
      refute replied_by_other in ids

      assert own_liked in ids
      assert own_boosted in ids
      assert own_replied in ids
    end

    test "exclude_interacted :local ignores a local author's own quote of their post, and counts another local user's",
         ctx do
      own_quoted = local_post(ctx.local)
      quoted_by_other = local_post(ctx.local)

      own_quote = local_quote(ctx.local, own_quoted)
      other_quote = local_quote(ctx.other, quoted_by_other, ctx.local)

      # control: each quote is a `Tagged` row on the quoted post, made by the quoter
      for {quote_id, quoted} <- [{own_quote, own_quoted}, {other_quote, quoted_by_other}] do
        assert Bonfire.Common.Repo.exists?(
                 from(t in Bonfire.Tag.Tagged, where: t.id == ^quote_id and t.tag_id == ^quoted)
               )
      end

      ids = feed_ids(ctx.admin, Map.put(@any_origin, :exclude_interacted, :local))

      # controls: the quotes are real posts that the feed lists, and without the key both quoted posts are listed
      assert own_quote in ids
      assert other_quote in ids
      assert quoted_by_other in feed_ids(ctx.admin, @any_origin)

      assert own_quoted in ids
      refute quoted_by_other in ids
    end

    test "exclude_interacted :remote ignores a remote author's own like, boost and reply, and counts another remote user's",
         ctx do
      own_liked = remote_post(@karen)
      own_boosted = remote_post(@karen)
      own_replied = remote_post(@karen)
      liked_by_other = remote_post(@karen)
      boosted_by_other = remote_post(@karen)
      replied_by_other = remote_post(@karen)

      remote_activity("Like", @karen, own_liked)
      remote_activity("Announce", @karen, own_boosted)
      remote_post(@karen, in_reply_to: own_replied)
      remote_activity("Like", @kip, liked_by_other)
      remote_activity("Announce", @kip, boosted_by_other)
      remote_post(@kip, in_reply_to: replied_by_other)

      ids = feed_ids(ctx.admin, %{exclude_interacted: :remote})

      refute liked_by_other in ids
      refute boosted_by_other in ids
      refute replied_by_other in ids

      assert own_liked in ids
      assert own_boosted in ids
      assert own_replied in ids
    end

    test "exclude_threads :local ignores a local author's own replies, and counts another local user's",
         ctx do
      only_mine = local_post(ctx.local)
      my_reply = local_reply(ctx.local, only_mine)
      shared = local_post(ctx.local)
      other_reply = local_reply(ctx.other, shared)

      ids = feed_ids(ctx.admin, Map.put(@any_origin, :exclude_threads, :local))

      assert only_mine in ids
      assert my_reply.id in ids

      refute shared in ids
      refute other_reply.id in ids
    end

    test "exclude_threads :remote ignores a remote author's own replies, and counts another remote user's",
         ctx do
      only_hers = remote_post(@karen)
      her_reply = remote_post(@karen, in_reply_to: only_hers)
      shared = remote_post(@karen)
      kip_reply = remote_post(@kip, in_reply_to: shared)

      ids = feed_ids(ctx.admin, %{exclude_threads: :remote})

      assert only_hers in ids
      assert her_reply in ids

      refute shared in ids
      refute kip_reply in ids
    end
  end

  describe "exclude_interacted" do
    test ":remote leaves out what a remote user replied to, and keeps what only a local user liked",
         ctx do
      replied_to = remote_post(@karen)
      reply = remote_post(@kip, in_reply_to: replied_to)
      liked = remote_post(@karen)
      untouched = remote_post(@karen)

      assert {:ok, _} = Bonfire.Social.Likes.like(ctx.local, liked)

      with_key = feed_ids(ctx.admin, %{exclude_interacted: :remote})
      without_key = feed_ids(ctx.admin)

      assert liked in with_key
      assert untouched in with_key
      assert reply in with_key
      refute replied_to in with_key

      for id <- [replied_to, reply, liked, untouched], do: assert(id in without_key)

      # the other way round: `:local` keeps what only a remote user replied to
      local_key = feed_ids(ctx.admin, %{exclude_interacted: :local})
      assert replied_to in local_key
      refute liked in local_key
    end

    test ":any leaves out what anyone interacted with, and keeps the rest", ctx do
      replied_to = remote_post(@karen)
      reply = remote_post(@kip, in_reply_to: replied_to)
      liked = remote_post(@karen)
      untouched = remote_post(@karen)

      assert {:ok, _} = Bonfire.Social.Likes.like(ctx.local, liked)

      with_key = feed_ids(ctx.admin, %{exclude_interacted: :any})

      assert untouched in with_key
      assert reply in with_key
      refute replied_to in with_key
      refute liked in with_key

      assert replied_to in feed_ids(ctx.admin)
      assert liked in feed_ids(ctx.admin)
    end

    test "a remote post a local user liked is left out with the key, kept without it", ctx do
      liked = remote_post(@karen)
      untouched = remote_post(@karen)

      assert {:ok, _} = Bonfire.Social.Likes.like(ctx.local, liked)

      assert_kept_only_when_untouched(ctx, :exclude_interacted, liked, untouched)
    end

    test "a remote post a local user boosted is left out with the key, kept without it", ctx do
      boosted = remote_post(@karen)
      untouched = remote_post(@karen)

      assert {:ok, _} = Bonfire.Social.Boosts.boost(ctx.local, boosted)

      assert_kept_only_when_untouched(ctx, :exclude_interacted, boosted, untouched)
    end

    test "a remote post a local user bookmarked is left out with the key, kept without it",
         ctx do
      bookmarked = remote_post(@karen)
      untouched = remote_post(@karen)

      assert {:ok, _} = Bonfire.Social.Bookmarks.bookmark(ctx.local, bookmarked)

      assert_kept_only_when_untouched(ctx, :exclude_interacted, bookmarked, untouched)
    end

    test "a remote post a local user replied to is left out with the key, kept without it",
         ctx do
      replied_to = remote_post(@karen)
      untouched = remote_post(@karen)

      local_reply(ctx.local, replied_to)

      assert_kept_only_when_untouched(ctx, :exclude_interacted, replied_to, untouched)
    end
  end

  describe "exclude_threads" do
    # a thread only counts for what someone other than the post's own author wrote, so each remote thread here has a second remote author
    test ":remote leaves out every thread with another remote author's post, keeps a local-only one",
         ctx do
      remote = remote_post(@karen)
      _kip_reply = remote_post(@kip, in_reply_to: remote)
      local = local_post(ctx.local)

      assert remote in feed_ids(ctx.admin, @any_origin)
      assert local in feed_ids(ctx.admin, @any_origin)

      with_key = feed_ids(ctx.admin, Map.put(@any_origin, :exclude_threads, :remote))
      assert local in with_key
      refute remote in with_key
    end

    test ":any leaves out every thread that has another person's post, and keeps lone posts",
         ctx do
      remote = remote_post(@karen)
      _kip_reply = remote_post(@kip, in_reply_to: remote)
      local = local_post(ctx.local)
      _other_reply = local_reply(ctx.other, local)
      lone_remote = remote_post(@karen)
      lone_local = local_post(ctx.local)

      with_key = feed_ids(ctx.admin, Map.put(@any_origin, :exclude_threads, :any))
      refute remote in with_key
      refute local in with_key
      assert lone_remote in with_key
      assert lone_local in with_key
    end

    test "a remote thread with a local reply two levels down is left out as a whole", ctx do
      opener = remote_post(@karen)
      remote_reply = remote_post(@kip, in_reply_to: opener)
      _local_reply = local_reply(ctx.local, remote_reply)

      untouched = remote_post(@karen)

      with_key = feed_ids(ctx.admin, %{exclude_threads: :local})
      without_key = feed_ids(ctx.admin)

      assert untouched in with_key
      refute opener in with_key
      refute remote_reply in with_key

      assert opener in without_key
      assert remote_reply in without_key
      assert untouched in without_key
    end
  end

  describe "exclude_followed_by" do
    test ":local leaves out a post by a remote author a local user follows", ctx do
      followed_post = remote_post(@karen)
      unfollowed_post = remote_post(@kip)

      {:ok, karen} = Simulate.fake_remote_user(@karen)
      assert {:ok, _} = Bonfire.Social.Graph.Follows.follow(ctx.local, karen)

      with_key = feed_ids(ctx.admin, %{exclude_followed_by: :local})
      without_key = feed_ids(ctx.admin)

      assert unfollowed_post in with_key
      refute followed_post in with_key

      assert followed_post in without_key
      assert unfollowed_post in without_key
    end

    # remote users' follows of each other are not recorded, so the remote follower follows a local author
    test ":remote leaves out a post by an author a remote user follows, keeps one a local user follows",
         ctx do
      followed_by_remote = local_post(ctx.local)
      followed_by_local = remote_post(@karen)
      untouched = remote_post(@kip)

      {:ok, karen} = Simulate.fake_remote_user(@karen)
      {:ok, kip} = Simulate.fake_remote_user(@kip)
      assert {:ok, _} = Bonfire.Social.Graph.Follows.follow(kip, ctx.local)
      assert {:ok, _} = Bonfire.Social.Graph.Follows.follow(ctx.local, karen)

      with_key = feed_ids(ctx.admin, Map.put(@any_origin, :exclude_followed_by, :remote))
      without_key = feed_ids(ctx.admin, @any_origin)

      assert followed_by_local in with_key
      assert untouched in with_key
      refute followed_by_remote in with_key

      assert followed_by_remote in without_key
      assert followed_by_local in without_key
    end

    test ":any leaves out a post by an author anyone follows", ctx do
      followed_by_remote = local_post(ctx.local)
      followed_by_local = remote_post(@karen)
      untouched = remote_post(@kip)

      {:ok, karen} = Simulate.fake_remote_user(@karen)
      {:ok, kip} = Simulate.fake_remote_user(@kip)
      assert {:ok, _} = Bonfire.Social.Graph.Follows.follow(kip, ctx.local)
      assert {:ok, _} = Bonfire.Social.Graph.Follows.follow(ctx.local, karen)

      with_key = feed_ids(ctx.admin, Map.put(@any_origin, :exclude_followed_by, :any))

      assert untouched in with_key
      refute followed_by_remote in with_key
      refute followed_by_local in with_key
    end
  end

  describe "exclude_creators" do
    test ":local keeps only what a remote creator made, :remote only what a local one made, :any neither",
         ctx do
      remote = remote_post(@karen)
      local = local_post(ctx.local)

      assert remote in feed_ids(ctx.admin, @any_origin)
      assert local in feed_ids(ctx.admin, @any_origin)

      local_key = feed_ids(ctx.admin, Map.put(@any_origin, :exclude_creators, :local))
      assert remote in local_key
      refute local in local_key

      remote_key = feed_ids(ctx.admin, Map.put(@any_origin, :exclude_creators, :remote))
      assert local in remote_key
      refute remote in remote_key

      any_key = feed_ids(ctx.admin, Map.put(@any_origin, :exclude_creators, :any))
      refute remote in any_key
      refute local in any_key
    end

    test "still takes creator ids, as before", ctx do
      remote = remote_post(@karen)
      local = local_post(ctx.local)

      with_key = feed_ids(ctx.admin, Map.put(@any_origin, :exclude_creators, [id(ctx.local)]))
      assert remote in with_key
      refute local in with_key
    end
  end

  describe "string and list forms, and invalid values" do
    test "strings give the same results as atoms", ctx do
      liked = remote_post(@karen)
      untouched = remote_post(@karen)
      assert {:ok, _} = Bonfire.Social.Likes.like(ctx.local, liked)

      assert feed_ids(ctx.admin, %{"exclude_interacted" => "local"}) ==
               feed_ids(ctx.admin, %{exclude_interacted: :local})

      refute liked in feed_ids(ctx.admin, %{"exclude_interacted" => "local"})
      assert untouched in feed_ids(ctx.admin, %{"exclude_interacted" => "local"})

      assert feed_ids(ctx.admin, %{exclude_interacted: [:local]}) ==
               feed_ids(ctx.admin, %{exclude_interacted: :local})

      assert feed_ids(ctx.admin, %{"visibility" => "public"}) ==
               feed_ids(ctx.admin, %{visibility: :public})

      assert untouched in feed_ids(ctx.admin, %{"visibility" => "public"})
    end

    test "a value that is not an origin or a visibility is a changeset error" do
      for key <- [:exclude_interacted, :exclude_threads, :exclude_followed_by] do
        assert {:error, %Ecto.Changeset{errors: errors}} = FeedFilters.validate(%{key => "foo"})
        assert Keyword.has_key?(errors, key)
      end

      assert {:error, %Ecto.Changeset{errors: errors}} =
               FeedFilters.validate(%{visibility: "foo"})

      assert Keyword.has_key?(errors, :visibility)

      assert {:ok, _} = FeedFilters.validate(%{visibility: "public"})
      assert {:ok, _} = FeedFilters.validate(%{exclude_interacted: "any"})
    end
  end

  describe "visibility :public" do
    test "a remote DM to a local user is left out with the key, a public post stays", ctx do
      public_post = remote_post(@karen)
      dm = remote_dm(@karen, ctx.admin)

      # the admin is the addressee, so sees it without the key
      assert dm in feed_ids(ctx.admin, @any_origin)
      assert public_post in feed_ids(ctx.admin, @any_origin)

      with_key = feed_ids(ctx.admin, Map.put(@any_origin, :visibility, :public))
      assert public_post in with_key
      refute dm in with_key
    end

    test "the key still applies when the viewer's own boundary check is skipped", ctx do
      public_post = remote_post(@karen)
      dm = remote_dm(@karen, ctx.local)

      skipping = [current_user: ctx.admin, skip_boundary_check: true]

      assert dm in feed_ids(skipping, @any_origin)
      assert public_post in feed_ids(skipping, @any_origin)

      with_key = feed_ids(skipping, Map.put(@any_origin, :visibility, :public))
      assert public_post in with_key
      refute dm in with_key
    end
  end

  describe "all four keys" do
    test "combine with origin: :remote, and count agrees with the page ids", ctx do
      kept = remote_post(@karen)
      liked = remote_post(@karen)
      assert {:ok, _} = Bonfire.Social.Likes.like(ctx.local, liked)
      dm = remote_dm(@karen, ctx.local)

      opts = [current_user: ctx.admin, skip_boundary_check: true]

      filters = %{
        exclude_interacted: :local,
        exclude_threads: :local,
        exclude_followed_by: :local,
        visibility: :public
      }

      # the DM is in the feed to start with, so leaving it out below is the key's doing
      assert dm in feed_ids(opts, @any_origin)

      ids = feed_ids(opts, filters)
      assert kept in ids
      refute liked in ids
      refute dm in ids

      assert Bonfire.Social.FeedLoader.count(
               Map.merge(%{origin: :remote, time_limit: 0}, filters),
               opts
             ) == length(ids)
    end
  end

  # the keys only drop what they say: the touched post goes, the untouched one stays, and without the key both are there
  defp assert_kept_only_when_untouched(ctx, key, touched, untouched) do
    with_key = feed_ids(ctx.admin, %{key => :local})
    without_key = feed_ids(ctx.admin)

    assert untouched in with_key
    refute touched in with_key

    assert touched in without_key
    assert untouched in without_key
  end

  # the object ids of remote activities, as `viewer` (a user, or the options for one) sees them
  defp feed_ids(viewer, extra_filters \\ %{}) do
    opts = if is_list(viewer), do: viewer, else: [current_user: viewer]

    {:ok, filters} =
      FeedFilters.validate(Map.merge(%{origin: :remote, time_limit: 0}, extra_filters))

    %{edges: edges} = FeedLoader.feed_filtered(:custom, filters, opts)

    Enum.map(edges, &e(&1, :activity, :object_id, nil))
  end

  # ingests a public remote Note by `author`, optionally a reply to a post we hold, returning its id
  defp remote_post(author, opts \\ []) do
    post_id = "#{author}/statuses/keep-#{System.unique_integer([:positive])}"

    object =
      %{
        "id" => post_id,
        "type" => "Note",
        "attributedTo" => author,
        "content" => "a remote post",
        "to" => [@public]
      }
      |> maybe_in_reply_to(opts[:in_reply_to])

    ingest!(author, post_id, object, [@public])
  end

  # a remote `Like` or `Announce` by `actor` of a post we hold
  defp remote_activity(type, actor, post_pointer_id) do
    {:ok, object} = ActivityPub.Object.get_cached(pointer: post_pointer_id)

    assert {:ok, _} =
             Transformer.handle_incoming(%{
               "type" => type,
               "id" =>
                 "#{actor}/activities/#{String.downcase(type)}-#{System.unique_integer([:positive])}",
               "actor" => actor,
               "to" => [@public],
               "object" => object.data["id"]
             })
  end

  # a remote Note addressed only to a local user
  defp remote_dm(author, local_user) do
    # a DM is a Message, which feeds leave out by default
    Process.put([:bonfire_social, Bonfire.Social.Feeds, :skip_types], [])

    {:ok, actor} = ActivityPub.Actor.get_cached(pointer: local_user)
    post_id = "#{author}/statuses/keep-dm-#{System.unique_integer([:positive])}"

    object = %{
      "id" => post_id,
      "type" => "Note",
      "attributedTo" => author,
      "content" => "a private remote note",
      "to" => [actor.ap_id]
    }

    ingest!(author, post_id, object, [actor.ap_id])
  end

  defp maybe_in_reply_to(object, nil), do: object

  defp maybe_in_reply_to(object, parent_id) do
    {:ok, parent} = ActivityPub.Object.get_cached(pointer: parent_id)
    Map.put(object, "inReplyTo", parent.data["id"])
  end

  defp ingest!(author, post_id, object, to) do
    assert {:ok, %{pointer: %{id: pointer_id}}} =
             Transformer.handle_incoming(%{
               "type" => "Create",
               "id" => post_id <> "/activity",
               "actor" => author,
               "to" => to,
               "object" => object
             })

    pointer_id
  end

  defp local_post(user) do
    assert {:ok, post} =
             Bonfire.Posts.publish(
               current_user: user,
               post_attrs: %{post_content: %{html_body: "a local post"}},
               boundary: "public"
             )

    post.id
  end

  # a post by `user` that quotes the post, which tags it with the quoted post; a quote of someone else's post is tagged once `owner`, the quoted post's author, accepts the request
  defp local_quote(user, quoted_id, owner \\ nil) do
    {:ok, quoted} = Bonfire.Common.Needles.get(quoted_id, skip_boundary_check: true)

    assert {:ok, post} =
             Bonfire.Posts.publish(
               current_user: user,
               post_attrs: %{post_content: %{html_body: "quoting"}},
               quotes: [quoted],
               boundary: "public"
             )

    if owner,
      do: assert({:ok, _} = Bonfire.Social.Quotes.accept_quote(post, quoted, current_user: owner))

    post.id
  end

  defp local_reply(user, reply_to_id) do
    assert {:ok, reply} =
             Bonfire.Posts.publish(
               current_user: user,
               post_attrs: %{
                 reply_to_id: reply_to_id,
                 post_content: %{html_body: "a local reply"}
               },
               boundary: "public"
             )

    reply
  end
end
