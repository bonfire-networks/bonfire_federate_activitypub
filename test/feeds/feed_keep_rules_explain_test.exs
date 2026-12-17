defmodule Bonfire.Federate.ActivityPub.FeedKeepRulesExplainTest do
  @moduledoc "The `exclude_interacted: :local` keep rule's plan on a remote post with thousands of edges: its `NOT EXISTS` over `Edge` (object, kinds) has to be served by one index on both columns, not by the object index with the kinds as a filter. Asserted on the plan, as a small table is scanned whatever the query's shape."
  use Bonfire.Federate.ActivityPub.DataCase, async: false

  # slow (inserts thousands of rows), so excluded by default: run it with `just test extensions/bonfire_federate_activitypub/test/feeds/feed_keep_rules_explain_test.exs --include explain`
  @moduletag :explain
  @moduletag :federation

  alias Bonfire.Common.Repo
  alias Bonfire.Social.FeedLoader

  @index "bonfire_data_edges_edge_object_id_table_id_index"
  # on the popular post: likes and boosts each, and follows (a kind the rule does not look at) three times that
  @edges_per_kind 500
  @follows 1500
  @plain_posts 2
  @likes_per_plain_post 10
  # posts in no feed asked about, each with many likes and as many follows: the edge table is large next to the few activities, and an object has many more edges than the rule wants, as in production
  @off_feed_posts 120
  @edges_per_off_feed_post 250

  defp generate_ids(n), do: for(_ <- 1..n, do: Needle.UID.generate())

  defp insert_remote_content! do
    post_table_id = Needle.Util.table_id(Bonfire.Data.Social.Post)
    peer_table_id = Needle.Util.table_id(Bonfire.Data.ActivityPub.Peer)
    user_table_id = Needle.Util.table_id(Bonfire.Data.Identity.User)
    like_table_id = Needle.Util.table_id(Bonfire.Data.Social.Like)
    boost_table_id = Needle.Util.table_id(Bonfire.Data.Social.Boost)
    follow_table_id = Needle.Util.table_id(Bonfire.Data.Social.Follow)
    verb_id = Bonfire.Boundaries.Verbs.get_id!(:create)

    feed_id =
      if Bonfire.Common.Config.get([Bonfire.Social.Feeds, :feed_origin_strategy], :or_filter) ==
           :addressed,
         do: Bonfire.Social.Feeds.named_feed_id(:remote_public),
         else: Bonfire.Social.Feeds.named_feed_id(:activity_pub)

    # one remote peer, and a remote subject per edge (the three kinds below share the subjects of the post's likers)
    peer_id = Needle.UID.generate()
    Repo.insert_all(Needle.Pointer, [%{id: peer_id, table_id: peer_table_id}])

    Repo.insert_all(Bonfire.Data.ActivityPub.Peer, [
      %{id: peer_id, ap_base_uri: "https://explain.local", display_hostname: "explain.local"}
    ])

    subjects = generate_ids(@edges_per_kind * 2 + @follows)
    Repo.insert_all(Needle.Pointer, Enum.map(subjects, &%{id: &1, table_id: user_table_id}))

    Repo.insert_all(
      Bonfire.Data.ActivityPub.Peered,
      Enum.map(
        subjects,
        &%{id: &1, peer_id: peer_id, canonical_uri: "https://explain.local/#{&1}"}
      )
    )

    # the popular post, and plain remote posts: each with an activity and a feed row, as in production
    popular = Needle.UID.generate()
    posts = [popular | generate_ids(@plain_posts)]
    author = hd(subjects)

    Repo.insert_all(Needle.Pointer, Enum.map(posts, &%{id: &1, table_id: post_table_id}))

    Repo.insert_all(
      Bonfire.Data.Social.Activity,
      Enum.map(posts, &%{id: &1, subject_id: author, verb_id: verb_id, object_id: &1})
    )

    Repo.insert_all(
      Bonfire.Data.Social.FeedPublish,
      Enum.map(posts, &%{id: &1, feed_id: feed_id})
    )

    # thousands of edges on the popular post: likes and boosts (which the rule looks at, all by remote subjects, so none excludes it and every one is checked) and follows (which it does not)
    edges =
      subjects
      |> Enum.zip(
        List.duplicate(like_table_id, @edges_per_kind) ++
          List.duplicate(boost_table_id, @edges_per_kind) ++
          List.duplicate(follow_table_id, @follows)
      )
      |> Enum.map(fn {subject, table_id} ->
        %{id: Needle.UID.generate(), subject_id: subject, object_id: popular, table_id: table_id}
      end)

    # likes on the plain posts, and follows on posts in no feed
    off_feed = generate_ids(@off_feed_posts)
    Repo.insert_all(Needle.Pointer, Enum.map(off_feed, &%{id: &1, table_id: post_table_id}))

    # the off-feed ones by local subjects (no `Peered` row), who are most of an instance's likers
    local_subjects = generate_ids(@edges_per_off_feed_post)
    Repo.insert_all(Needle.Pointer, Enum.map(local_subjects, &%{id: &1, table_id: user_table_id}))

    edge_counts =
      Enum.map(tl(posts), &{&1, like_table_id, subjects, @likes_per_plain_post}) ++
        Enum.map(off_feed, &{&1, follow_table_id, local_subjects, @edges_per_off_feed_post}) ++
        Enum.map(off_feed, &{&1, like_table_id, local_subjects, @edges_per_off_feed_post})

    other_edges =
      for {post, table_id, from, n} <- edge_counts, subject <- Enum.take(from, n) do
        %{id: Needle.UID.generate(), subject_id: subject, object_id: post, table_id: table_id}
      end

    for chunk <- Enum.chunk_every(edges ++ other_edges, 5000) do
      Repo.insert_all(Needle.Pointer, Enum.map(chunk, &%{id: &1.id, table_id: &1.table_id}))
      Repo.insert_all(Bonfire.Data.Edges.Edge, chunk)
    end

    # stats of every table the plan touches, so they don't depend on leftovers or autovacuum
    for table <- [
          "bonfire_data_edges_edge",
          "bonfire_data_activity_pub_peered",
          "bonfire_data_social_activity",
          "bonfire_data_social_feed_publish",
          "pointers_pointer"
        ] do
      Repo.query!("ANALYZE " <> table)
    end

    popular
  end

  # runs the real `FeedLoader.count/2`, catching the SQL it sends (no seam in the code under test), and explains that
  defp explain_count(filters, opts) do
    test_pid = self()
    handler = "keep-rules-explain-#{System.unique_integer()}"

    :telemetry.attach(
      handler,
      [:bonfire, :common, :repo, :query],
      fn _event, _measurements, meta, _ -> send(test_pid, {:sql, meta.query, meta.params}) end,
      nil
    )

    count = FeedLoader.count(filters, opts)
    :telemetry.detach(handler)

    # the count is the last query sent
    {sql, params} = last_sql(nil)
    assert sql =~ "count(", "no count query was seen: #{inspect(sql)}"

    %{rows: rows} = Repo.query!("EXPLAIN " <> sql, params)
    {count, rows |> List.flatten() |> Enum.join("\n")}
  end

  defp last_sql(acc) do
    receive do
      {:sql, sql, params} -> last_sql({sql, params})
    after
      0 -> acc
    end
  end

  test "exclude_interacted: :local looks up the edges of an object by its id and kind in one index" do
    insert_remote_content!()
    me = fake_user!(fake_account!())

    {count, plan} =
      explain_count(
        %{origin: :remote, time_limit: 0, exclude_interacted: :local},
        current_user: me,
        skip_boundary_check: true
      )

    # control: the popular post and the plain ones are all counted, so the rule did not drop the popular one
    assert count == @plain_posts + 1

    # the plan lines about the edge table and its filters (the whole plan is long, and failure output cuts it)
    edge_lines =
      plan
      |> String.split("\n")
      |> Enum.filter(&(&1 =~ ~r/edge|Filter|Index Cond/))
      |> Enum.join("\n")

    assert plan =~ "bonfire_data_edges_edge", "the rule's edge lookup is missing:\n#{edge_lines}"
    assert plan =~ @index, "expected the (object_id, table_id) index:\n#{edge_lines}"

    refute plan =~ ~r/Filter: \(?\(?table_id/,
           "table_id is filtered on an object_id-only scan:\n#{edge_lines}"
  end
end
