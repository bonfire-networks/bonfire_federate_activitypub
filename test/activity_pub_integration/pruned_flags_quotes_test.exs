defmodule Bonfire.Federate.ActivityPub.PrunedFlagsQuotesTest do
  @moduledoc """
  Reports and quote requests about a remote post keep working once `ActivityPub.Pruner` has deleted the AP rows of that post: Bonfire still holds the post, with its `Peered` canonical URI.
  """
  use Bonfire.Federate.ActivityPub.DataCase, async: false

  @moduletag :federation

  import Tesla.Mock

  alias ActivityPub.Federator.Transformer
  alias Bonfire.Posts
  alias Bonfire.Social.Flags
  alias Bonfire.Social.Quotes
  alias Bonfire.Federate.ActivityPub.Incoming

  @author "https://mocked.local/users/karen"
  @reporter "https://mocked.local/users/jo"
  @public "https://www.w3.org/ns/activitystreams#Public"

  setup do
    post_id = "#{@author}/statuses/pruned-#{System.unique_integer([:positive])}"

    note = %{
      "@context" => "https://www.w3.org/ns/activitystreams",
      "id" => post_id,
      "type" => "Note",
      "attributedTo" => @author,
      "content" => "a remote post",
      "to" => [@public]
    }

    # the remote still serves the post, as it does after Bonfire pruned its copy of the AP row
    mock(fn
      %{method: :get, url: ^post_id} -> json(note)
      %{method: :get, url: @author} -> json(Simulate.actor_json(@author))
      %{method: :get, url: @reporter} -> json(Simulate.actor_json(@reporter))
      %{method: :get} -> %Tesla.Env{status: 404, body: ""}
    end)

    assert {:ok, %{pointer: %{id: pointer_id}}} =
             Transformer.handle_incoming(%{
               "type" => "Create",
               "id" => post_id <> "/activity",
               "actor" => @author,
               "to" => [@public],
               "object" => %{
                 "id" => post_id,
                 "type" => "Note",
                 "attributedTo" => @author,
                 "content" => "a remote post",
                 "to" => [@public]
               }
             })

    {:ok, post} = Posts.read(pointer_id, skip_boundary_check: true)

    %{post_id: post_id, post: repo().maybe_preload(post, :peered)}
  end

  defp flag!(actor, post_id) do
    ActivityPub.flag(%{
      actor: actor,
      context: nil,
      account: nil,
      statuses: [post_id],
      content: "spam",
      local: false
    })
  end

  defp flagged?(post),
    do:
      Flags.flagged?(
        Bonfire.Federate.ActivityPub.AdapterUtils.get_character_by_ap_id!(@reporter),
        post
      )

  describe "an incoming Undo of a Flag of a remote post" do
    for pruned? <- [false, true] do
      test "withdraws the report (post's AP rows pruned: #{pruned?})", ctx do
        {:ok, actor} = ActivityPub.Actor.get_cached_or_fetch(ap_id: @reporter)
        assert {:ok, ap_flag} = flag!(actor, ctx.post_id)
        assert {:ok, _} = Incoming.receive_activity(ap_flag)
        assert flagged?(ctx.post), "control: the report arrived"

        assert {:ok, ap_undo} = ActivityPub.unflag(%{actor: actor, flag: ap_flag})
        if unquote(pruned?), do: prune_ap_rows!([ctx.post_id, ctx.post_id <> "/activity"])

        Incoming.receive_activity(ap_undo)

        refute flagged?(ctx.post), "the report should be withdrawn"
      end
    end
  end

  describe "a quote of a remote post" do
    setup ctx do
      me = fake_user!()

      {:ok, quote_post} =
        Posts.publish(
          current_user: me,
          post_attrs: %{post_content: %{html_body: "Quoting!"}},
          quotes: [ctx.post],
          boundary: "public"
        )

      assert {:ok, _request} = Quotes.requested(quote_post, ctx.post)

      # what `Quotes.ap_publish_activity/3` sends, which tests do not run
      {:ok, actor} = ActivityPub.Actor.get_cached(pointer: me.id)
      {:ok, ap_quoted} = ActivityPub.Object.get_cached(ap_id: ctx.post_id)
      {:ok, ap_instrument} = ActivityPub.Object.get_cached(pointer: quote_post.id)

      {:ok, ap_request} =
        ActivityPub.quote_request(%{
          actor: actor,
          object: ap_quoted,
          instrument: ap_instrument,
          local: true
        })

      %{me: me, actor: actor, quote_post: quote_post, ap_request: ap_request}
    end

    defp accept!(ctx, from \\ @author) do
      Transformer.handle_incoming(%{
        "type" => "Accept",
        "id" => "https://mocked.local/activities/accept/#{System.unique_integer([:positive])}",
        "actor" => from,
        "to" => [ctx.actor.ap_id],
        "object" => ctx.ap_request.data["id"],
        "result" => "https://mocked.local/authorizations/#{System.unique_integer([:positive])}"
      })
    end

    test "an Accept from an actor the request was not sent to is still refused (post's AP rows pruned)",
         ctx do
      prune_ap_rows!([ctx.post_id, ctx.post_id <> "/activity"])

      refute match?({:ok, _}, accept!(ctx, @reporter))
      assert Quotes.requested?(ctx.quote_post, ctx.post)
      assert Bonfire.Social.Tags.list_tags_quote(ctx.quote_post) == []
    end

    for pruned? <- [false, true] do
      test "the remote Accept of its request applies (post's AP rows pruned: #{pruned?})", ctx do
        assert Quotes.requested?(ctx.quote_post, ctx.post),
               "control: the quote is waiting for the Accept"

        assert Bonfire.Social.Tags.list_tags_quote(ctx.quote_post) == []

        if unquote(pruned?), do: prune_ap_rows!([ctx.post_id, ctx.post_id <> "/activity"])

        assert {:ok, _} = accept!(ctx)

        assert [%{id: quoted_id}] = Bonfire.Social.Tags.list_tags_quote(ctx.quote_post)
        assert quoted_id == ctx.post.id
      end

      test "its outgoing quote field is the remote post's AP id (post's AP rows pruned: #{pruned?})",
           ctx do
        assert {:ok, _} = accept!(ctx)

        if unquote(pruned?), do: prune_ap_rows!([ctx.post_id, ctx.post_id <> "/activity"])

        {fields, _tags} = Quotes.ap_quote_fields(ctx.actor, ctx.quote_post)
        assert fields["quote"] == ctx.post_id
      end
    end
  end

  describe "a quote request for a remote post, from a local quote" do
    defp queued_quote_requests do
      Oban.Testing.all_enqueued(repo(), worker: ActivityPub.Federator.Workers.PublisherWorker)
      |> Enum.filter(&(&1.args["op"] == "publish"))
      |> Enum.flat_map(fn %{args: %{"activity_id" => activity_id}} ->
        case ActivityPub.Object.get_cached(id: activity_id) do
          {:ok, %{data: %{"type" => "QuoteRequest"} = data}} -> [data]
          _ -> []
        end
      end)
    end

    for pruned? <- [false, true] do
      test "is sent to the quoted post's author (post's AP rows pruned: #{pruned?})", ctx do
        if unquote(pruned?), do: prune_ap_rows!([ctx.post_id, ctx.post_id <> "/activity"])

        assert queued_quote_requests() == [], "control: no request before the quote"

        # publishing a quote of it asks for its approval, which federates the request
        assert {:ok, _quote_post} =
                 Posts.publish(
                   current_user: fake_user!(),
                   post_attrs: %{post_content: %{html_body: "Quoting!"}},
                   quotes: [ctx.post],
                   boundary: "public"
                 )

        assert [%{"object" => object}] = queued_quote_requests()
        assert if(is_map(object), do: object["id"], else: object) == ctx.post_id
      end
    end
  end

  describe "an incoming Reject of a quote request for a remote post" do
    setup ctx do
      me = fake_user!()

      {:ok, quote_post} =
        Posts.publish(
          current_user: me,
          post_attrs: %{post_content: %{html_body: "Quoting!"}},
          quotes: [ctx.post],
          boundary: "public"
        )

      assert {:ok, _request} = Quotes.requested(quote_post, ctx.post)

      {:ok, actor} = ActivityPub.Actor.get_cached(pointer: me.id)
      {:ok, ap_quoted} = ActivityPub.Object.get_cached(ap_id: ctx.post_id)
      {:ok, ap_instrument} = ActivityPub.Object.get_cached(pointer: quote_post.id)

      {:ok, ap_request} =
        ActivityPub.quote_request(%{
          actor: actor,
          object: ap_quoted,
          instrument: ap_instrument,
          local: true
        })

      %{actor: actor, quote_post: quote_post, ap_request: ap_request}
    end

    for pruned? <- [false, true] do
      test "applies: the quote stays unapproved (post's AP rows pruned: #{pruned?})", ctx do
        assert Quotes.requested?(ctx.quote_post, ctx.post), "control: the quote is waiting"

        if unquote(pruned?), do: prune_ap_rows!([ctx.post_id, ctx.post_id <> "/activity"])

        assert {:ok, _} =
                 Transformer.handle_incoming(%{
                   "type" => "Reject",
                   "id" =>
                     "https://mocked.local/activities/reject/#{System.unique_integer([:positive])}",
                   "actor" => @author,
                   "to" => [ctx.actor.ap_id],
                   "object" => ctx.ap_request.data["id"]
                 })

        assert Bonfire.Social.Tags.list_tags_quote(ctx.quote_post) == []

        refute Quotes.requested?(ctx.quote_post, ctx.post),
               "the rejected request is no longer pending"
      end
    end
  end
end
