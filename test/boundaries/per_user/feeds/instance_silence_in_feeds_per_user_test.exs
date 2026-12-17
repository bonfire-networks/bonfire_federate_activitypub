defmodule Bonfire.Federate.ActivityPub.Boundaries.SilenceFeedsPerUserTest do
  use Bonfire.Federate.ActivityPub.DataCase, async: false
  import Tesla.Mock
  alias ActivityPub.Config
  alias Bonfire.Federate.ActivityPub.BoundariesMRF
  alias Bonfire.Data.ActivityPub.Peered

  @remote_actor "https://mocked.local/users/karen"
  @local_actor "alice"

  setup_all do
    # TODO: move this into fixtures
    mock_global(fn
      %{method: :get, url: @remote_actor} ->
        json(Simulate.actor_json(@remote_actor))
    end)
  end

  # test "shows in fediverse feed an incoming Note with no per-user silencing" do
  #   local_user = fake_user!(@local_actor)
  #   {:ok, post} = receive_remote_activity_to([local_user, ActivityPub.Config.public_uri()])
  #   |> debug("ppppooost")

  #   # |> debug()
  #   assert Bonfire.Social.FeedLoader.feed_contains?(:remote, post, local_user)
  # end

  # `assert Blocks.block(…)` alone passes on `{:error, _}` too, since an error tuple is truthy, so these pin the SHAPE
  test "silencing an instance reports success" do
    local_user = fake_user!()
    assert {:ok, instance} = Bonfire.Federate.ActivityPub.Instances.get_or_create(@remote_actor)

    assert {:ok, _} =
             Bonfire.Boundaries.Blocks.block(instance, :silence, current_user: local_user)

    assert Bonfire.Federate.ActivityPub.Instances.instance_blocked?(instance, :silence,
             current_user: local_user
           )
  end

  # what the pages have: the instance's own id, or on the lists of who is blocked the id of its circle
  for type <- [:silence, :ghost, :block], given <- [:instance, :circle] do
    test "a #{type} of an instance can be lifted by the id of its #{given}" do
      local_user = fake_user!()
      assert {:ok, instance} = Bonfire.Federate.ActivityPub.Instances.get_or_create(@remote_actor)

      assert {:ok, _} =
               Bonfire.Boundaries.Blocks.block(instance, unquote(type), current_user: local_user)

      id =
        case unquote(given) do
          :instance ->
            instance.id

          :circle ->
            {:ok, circle} =
              Bonfire.Federate.ActivityPub.Instances.get_instance_circle(
                instance.display_hostname
              )

            circle.id
        end

      assert {:ok, _} =
               Bonfire.Boundaries.Blocks.unblock(id, unquote(type), current_user: local_user)

      for half <- [:silence, :ghost] do
        refute Bonfire.Federate.ActivityPub.Instances.instance_blocked?(instance, half,
                 current_user: local_user
               )
      end
    end
  end

  # its `Peer` can't be made with federation off, so the circle is silenced as before rather than the silence failing
  test "silencing a domain with federation off still silences its circle" do
    local_user = fake_user!()

    {:ok, circle} =
      Bonfire.Federate.ActivityPub.Instances.get_or_create_instance_circle("mocked.local")

    Process.put(
      [:bonfire_federate_activitypub, Bonfire.Federate.ActivityPub.Instances, :modularity],
      :disabled
    )

    assert {:ok, _} = Bonfire.Boundaries.Blocks.block(circle, :silence, current_user: local_user)

    assert Bonfire.Boundaries.Blocks.is_blocked?(circle, :silence, current_user: local_user)
  end

  # blocked by its domain, as the Silenced list lets you, so it has a circle and no `Peer`, unless it is contacted later
  for later <- [:never, :contacted] do
    test "silencing a domain can be lifted from the list, #{later} since" do
      local_user = fake_user!()

      {:ok, circle} =
        Bonfire.Federate.ActivityPub.Instances.get_or_create_instance_circle("mocked.local")

      assert {:ok, _} =
               Bonfire.Boundaries.Blocks.block(circle, :silence, current_user: local_user)

      if unquote(later) == :contacted,
        do: {:ok, _} = Bonfire.Federate.ActivityPub.Instances.get_or_create(@remote_actor)

      assert {:ok, _} =
               Bonfire.Boundaries.Blocks.unblock(circle.id, :silence, current_user: local_user)

      refute Bonfire.Federate.ActivityPub.Instances.instance_blocked?(circle, :silence,
               current_user: local_user
             )

      refute Bonfire.Boundaries.Circles.is_encircled_by?(local_user, circle),
             "they are not left counted as someone of that instance"
    end
  end

  # the Silenced list passes the circle a domain resolved to, rather than the `Peer`
  for first <- [:post, :silence] do
    test "silencing an instance by its domain hides its posts, with the #{first} first" do
      me = fake_user!()
      someone_else = fake_user!()

      receive_post = fn ->
        {:ok, post} =
          receive_remote_activity_to([me, someone_else, ActivityPub.Config.public_uri()])

        post
      end

      {:ok, circle} =
        Bonfire.Federate.ActivityPub.Instances.get_or_create_instance_circle("mocked.local")

      silence = fn ->
        assert {:ok, _} = Bonfire.Boundaries.Blocks.block(circle, :silence, current_user: me)
      end

      post =
        if unquote(first) == :post do
          post = receive_post.()
          assert Bonfire.Social.FeedLoader.feed_contains?(:remote, post, me)
          silence.()
          post
        else
          silence.()
          receive_post.()
        end

      refute Bonfire.Social.FeedLoader.feed_contains?(:remote, post, me)
      assert Bonfire.Social.FeedLoader.feed_contains?(:remote, post, someone_else)

      refute Bonfire.Boundaries.Circles.is_encircled_by?(me, circle),
             "they are not counted as someone of that instance"

      assert {:ok, _} = Bonfire.Boundaries.Blocks.unblock(circle.id, :silence, current_user: me)
      assert Bonfire.Social.FeedLoader.feed_contains?(:remote, post, me)
    end
  end

  test "ghosting an instance reports success, and takes effect" do
    local_user = fake_user!()
    assert {:ok, instance} = Bonfire.Federate.ActivityPub.Instances.get_or_create(@remote_actor)

    assert {:ok, _} = Bonfire.Boundaries.Blocks.block(instance, :ghost, current_user: local_user)

    assert Bonfire.Federate.ActivityPub.Instances.instance_blocked?(instance, :ghost,
             current_user: local_user
           )
  end

  # a block with no type is both a ghost and a silence, which do opposite-facing jobs: success has to mean BOTH took effect, not whichever finished first
  test "a block of an instance with no type reports success only when both halves applied" do
    local_user = fake_user!()
    assert {:ok, instance} = Bonfire.Federate.ActivityPub.Instances.get_or_create(@remote_actor)

    case Bonfire.Boundaries.Blocks.block(instance, nil, current_user: local_user) do
      {:ok, _} ->
        assert Bonfire.Federate.ActivityPub.Instances.instance_blocked?(instance, :ghost,
                 current_user: local_user
               ),
               "reported success, so the ghost half applied"

        assert Bonfire.Federate.ActivityPub.Instances.instance_blocked?(instance, :silence,
                 current_user: local_user
               ),
               "reported success, so the silence half applied"

      {:error, _} ->
        refute Bonfire.Federate.ActivityPub.Instances.instance_blocked?(instance, :silence,
                 current_user: local_user
               ) and
                 Bonfire.Federate.ActivityPub.Instances.instance_blocked?(instance, :ghost,
                   current_user: local_user
                 ),
               "reported failure, so at least one half did not apply"
    end
  end

  test "does not show in my_feed an incoming Note from a per-user silenced instance (from an actor I am not following)" do
    local_user = fake_user!(@local_actor)

    assert {:ok, instance} = Bonfire.Federate.ActivityPub.Instances.get_or_create(@remote_actor)
    # |> debug

    assert Bonfire.Boundaries.Blocks.block(instance, :silence, current_user: local_user)

    assert Bonfire.Federate.ActivityPub.Instances.instance_blocked?(instance, :silence,
             current_user: local_user
           )

    {:ok, post} = receive_remote_activity_to([local_user, ActivityPub.Config.public_uri()])

    refute Bonfire.Social.FeedLoader.feed_contains?(:my, post, local_user)
  end

  test "does not show in my_feed an incoming Note from a per-user silenced instance (from an actor that I am already following)" do
    local_user = fake_user!(@local_actor)

    {:ok, remote_actor} = ActivityPub.Actor.get_cached_or_fetch(ap_id: @remote_actor)

    assert {:ok, remote_user} = Bonfire.Me.Users.by_username(remote_actor.username)

    Bonfire.Social.Graph.Follows.follow(local_user, remote_user)

    Bonfire.Federate.ActivityPub.Instances.get_or_create(@remote_actor)
    ~> Bonfire.Boundaries.Blocks.block(:silence, current_user: local_user)

    {:ok, post} = receive_remote_activity_to([local_user, ActivityPub.Config.public_uri()])

    refute Bonfire.Social.FeedLoader.feed_contains?(:my, post, local_user)
  end

  test "hides a Post in feeds from a remote instance that was per-user silenced later" do
    local_user = fake_user!(@local_actor)
    {:ok, post} = receive_remote_activity_to([local_user, ActivityPub.Config.public_uri()])

    {:ok, remote_actor} = ActivityPub.Actor.get_cached_or_fetch(ap_id: @remote_actor)
    assert {:ok, remote_user} = Bonfire.Me.Users.by_username(remote_actor.username)

    assert {:ok, instance} =
             Bonfire.Federate.ActivityPub.Instances.get_or_create(@remote_actor)
             |> debug("inssstance")

    assert Bonfire.Boundaries.Circles.is_encircled_by?(remote_user, instance)

    assert Bonfire.Social.FeedLoader.feed_contains?(:remote, post, local_user)

    assert Bonfire.Boundaries.Blocks.block(instance, :silence, current_user: local_user)

    assert Bonfire.Federate.ActivityPub.Instances.instance_blocked?(instance, :silence,
             current_user: local_user
           )

    assert Bonfire.Federate.ActivityPub.Peered.actor_blocked?(remote_user, :silence,
             current_user: local_user
           )

    # refute Bonfire.Boundaries.can?(local_user, :read, post) 

    # assert Bonfire.Boundaries.Blocks.is_blocked?(remote_user, :silence,
    #          current_user: local_user
    #        ) 

    refute Bonfire.Social.FeedLoader.feed_contains?(:remote, post, local_user)

    # we show it once again
    assert Bonfire.Boundaries.Blocks.unblock(instance, :silence, current_user: local_user)
    assert Bonfire.Social.FeedLoader.feed_contains?(:remote, post, local_user)
  end

  test "does not show in any feeds a Post for an incoming Note from a previously per-user silenced instance" do
    local_user = fake_user!(@local_actor)

    assert {:ok, instance} = Bonfire.Federate.ActivityPub.Instances.get_or_create(@remote_actor)
    # |> debug

    assert Bonfire.Boundaries.Blocks.block(instance, :silence, current_user: local_user)

    assert Bonfire.Federate.ActivityPub.Instances.instance_blocked?(instance, :silence,
             current_user: local_user
           )

    {:ok, post} = receive_remote_activity_to([local_user, ActivityPub.Config.public_uri()])

    refute Bonfire.Social.FeedLoader.feed_contains?(:remote, post, local_user)
  end
end
