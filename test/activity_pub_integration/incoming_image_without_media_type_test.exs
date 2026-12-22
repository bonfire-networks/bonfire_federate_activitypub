defmodule Bonfire.Federate.ActivityPub.IncomingImageWithoutMediaTypeTest do
  @moduledoc """
  A post with only an image whose attachment has no `mediaType` and no file extension, as bsky.brid.gy sends a Bluesky post: a `Note` with empty content and an `Image` whose url is a `getBlob` one.

  The post arrives with the image as a link to its origin, and the job that stores the file (`Bonfire.Files.RemoteMediaWorker`) gets its real type from what the server answers.
  """
  use Bonfire.Federate.ActivityPub.ConnCase, async: false
  use Oban.Testing, repo: Bonfire.Common.Repo
  @moduletag :federation
  import Tesla.Mock
  import Bonfire.Files.RemoteTestServers

  alias Bonfire.Files.Media
  alias Bonfire.Files.RemoteMediaWorker

  @poster "https://mocked.local/users/karen"
  @public "https://www.w3.org/ns/activitystreams#Public"
  @jpeg File.read!(Path.expand("../../../bonfire_files/test/fixtures/tn_150.jpg", __DIR__))
  @alt "A heron standing in shallow water"

  setup_all do
    mock_global(fn
      %{method: :get, url: @poster} ->
        json(Simulate.actor_json(@poster))

      env ->
        apply(ActivityPub.Test.HttpRequestMock, :request, [env])
    end)

    :ok
  end

  setup do
    Process.put(:federating, true)
    :ok
  end

  defp blob_url(content_type, body) do
    server = static_server(:blob, content_type, body)

    URI.to_string(%{
      server
      | path: "/xrpc/com.atproto.sync.getBlob",
        query:
          "did=did:plc:z72i7hdynmk6r22z27h6tvur&cid=bafkreibme22gw2h7y2h7tg2fhqotaqjucnbc24deqo72b6mkl2egezxhvy"
    })
  end

  defp receive_image_only_note(url) do
    id = "#{@poster}/notes/#{Needle.UID.generate()}"

    {:ok, data} =
      ActivityPub.Federator.Transformer.handle_incoming(%{
        "@context" => "https://www.w3.org/ns/activitystreams",
        "type" => "Create",
        "id" => id <> "/create",
        "actor" => @poster,
        "to" => [@public],
        "object" => %{
          "type" => "Note",
          "id" => id,
          "attributedTo" => @poster,
          "content" => "",
          "contentMap" => %{"en" => ""},
          "to" => [@public],
          "published" => DateTime.utc_now() |> DateTime.to_iso8601(),
          "attachment" => [%{"type" => "Image", "url" => url, "name" => @alt}]
        }
      })

    assert {:ok, post} = Bonfire.Federate.ActivityPub.Incoming.receive_activity(data)
    Bonfire.Common.Repo.preload(post, files: :media)
  end

  # what the job that keeps a remote file does, with a real request to the blob server
  defp store_file(media) do
    use_real_http_adapter()
    on_exit(fn -> File.rm_rf!("data/uploads/#{media.creator_id}") end)
    result = perform_job(RemoteMediaWorker, %{"media_id" => media.id})
    assert {:ok, stored} = Media.one(id: media.id)
    {result, stored}
  end

  test "the post arrives with its image and alt text, and the stored file is a JPEG" do
    url = blob_url("image/jpeg", @jpeg)

    assert [%{media: media}] = receive_image_only_note(url).files
    assert %{path: ^url, media_type: "image/*", metadata: %{"alt" => @alt}} = media

    assert {:ok, stored} = store_file(media)
    assert_received {:blob, :hit}

    assert %{media_type: "image/jpeg", file: %Entrepot.Locator{}, metadata: %{"alt" => @alt}} =
             stored
  end

  test "a blob answered as text/html is not stored as an image" do
    url = blob_url("text/html", "<!DOCTYPE html><html><body>not an image</body></html>")

    assert [%{media: media}] = receive_image_only_note(url).files

    assert {{:cancel, %Bonfire.Fail{code: :file_type_not_allowed}}, stored} = store_file(media)
    assert_received {:blob, :hit}
    assert %{file: nil, path: ^url} = stored
  end
end
