# dev/test-only, like `Testing.Interop`: not compiled into prod releases at all
if Application.compile_env(:bonfire, :env) in [:test, :dev] do
  defmodule Bonfire.Federate.ActivityPub.Testing.MastodonApi do
    @moduledoc """
    A small client for acting as a person on a remote server that speaks the Mastodon-compatible API (Mastodon, GoToSocial, Akkoma, Pleroma, Sharkey, Firefish, Mitra), for the live account tests: look an account up, follow it, read the timelines, post and delete.

    A client is built from a base URL and an access token. `from_env/1` reads them from `LIVE_TEST_<NAME>_URL` and `LIVE_TEST_<NAME>_TOKEN` (`.env` is git-ignored, so that is where they belong), and gives `nil` when either is unset, so a test can skip itself. The token needs the `read`, `write` and `follow` scopes.

    Every call returns `{:ok, decoded_json}`, or `{:error, {status, body}}` for a refusal so a failing run says why, or `{:error, reason}` when the request never got an answer.
    """

    alias Bonfire.Common.HTTP

    defstruct [:base, :token]

    @type t :: %__MODULE__{base: String.t(), token: String.t()}

    @doc "A client for `base_url`, acting as the owner of `token`."
    def new(base_url, token) do
      if blank?(base_url) or blank?(token),
        do: raise(ArgumentError, "a Mastodon API client needs both a URL and a token"),
        else: %__MODULE__{base: String.trim_trailing(base_url, "/"), token: token}
    end

    @doc "The client for `LIVE_TEST_<NAME>_URL` and `LIVE_TEST_<NAME>_TOKEN`, or `nil` if either is not set."
    def from_env(name) do
      key = name |> to_string() |> String.upcase()
      url = System.get_env("LIVE_TEST_#{key}_URL")
      token = System.get_env("LIVE_TEST_#{key}_TOKEN")

      if blank?(url) or blank?(token), do: nil, else: new(url, token)
    end

    @doc """
    Finds the account for `handle` (`@name@host`, `name@host`, or its URL), making the server fetch it from its home if it does not know it yet (`resolve=true`). Another account the search returns along with it is not taken for it: no match is `{:error, :not_found}`.
    """
    def resolve_account(%__MODULE__{} = client, handle) do
      wanted = handle |> to_string() |> String.trim_leading("@") |> String.downcase()

      with {:ok, %{"accounts" => accounts}} <-
             get(client, "/api/v2/search", q: handle, resolve: true, limit: 5) do
        case Enum.find(accounts, &account_matches?(&1, wanted)) do
          nil -> {:error, :not_found}
          account -> {:ok, account}
        end
      end
    end

    defp account_matches?(account, wanted) do
      [account["acct"], account["url"], account["uri"]]
      |> Enum.any?(&(is_binary(&1) and String.downcase(&1) == wanted))
    end

    @doc "The token's own account (its `acct`, `url`, `id`), for a test that needs to say who it is acting as."
    def verify_credentials(%__MODULE__{} = client),
      do: get(client, "/api/v1/accounts/verify_credentials")

    def follow(%__MODULE__{} = client, account_id),
      do: post(client, "/api/v1/accounts/#{account_id}/follow")

    def unfollow(%__MODULE__{} = client, account_id),
      do: post(client, "/api/v1/accounts/#{account_id}/unfollow")

    @doc "The relationship of the token's account with `account_id` (is it following, is it waiting for approval)."
    def relationship(%__MODULE__{} = client, account_id) do
      with {:ok, [relationship | _]} <-
             get(client, "/api/v1/accounts/relationships", [{"id[]", account_id}]) do
        {:ok, relationship}
      end
    end

    @doc "The home timeline, newest first. Options: `:limit` (default 40)."
    def home_timeline(%__MODULE__{} = client, opts \\ []),
      do: get(client, "/api/v1/timelines/home", limit: opts[:limit] || 40)

    @doc """
    Whether a home timeline `entry` is the post `ap_id` as a follower of the group `group_url` sees it. Servers differ: most show a boost by the group, while one that files a relayed post under the group itself (Mitra) shows the post as its author's status with a `group` field. Both count; a post with no group, or in another one, does not.
    """
    def shows_post?(entry, ap_id, group_url) do
      get_in(entry, ["reblog", "uri"]) == ap_id or
        (entry["uri"] == ap_id and get_in(entry, ["group", "actor_id"]) == group_url)
    end

    @doc "The home-timeline entries that show the post `ap_id` as a post in the group (`shows_post?/3`): `[]` when it is not there, `nil` on a failed read, so `Interop.await/2` tries again."
    def entries_showing(%__MODULE__{} = client, ap_id, group_url) do
      case home_timeline(client, limit: 40) do
        {:ok, statuses} -> Enum.filter(statuses, &shows_post?(&1, ap_id, group_url))
        _ -> nil
      end
    end

    @doc "Whether the home timeline shows the post `ap_id` in the group with `text` in its content; `false` on a failed read, so `Interop.await/2` tries again."
    def shows_text?(%__MODULE__{} = client, ap_id, group_url, text) do
      case entries_showing(client, ap_id, group_url) do
        entries when is_list(entries) ->
          Enum.any?(entries, &((shown_post(&1)["content"] || "") =~ text))

        _ ->
          false
      end
    end

    @doc "Whether the home timeline holds the status with this AP id (`uri`) with `text` in its content; `false` when it does not, or on a failed read, so `Interop.await/2` tries again. For a post that is not in a group (`shows_text?/4` is for one that is)."
    def shows_status_text?(%__MODULE__{} = client, ap_id, text) do
      case home_timeline(client, limit: 40) do
        {:ok, statuses} ->
          Enum.any?(statuses, &(&1["uri"] == ap_id and (&1["content"] || "") =~ text))

        _ ->
          false
      end
    end

    @doc "The post itself: inside the boost when the timeline entry is one, else the entry."
    def shown_post(entry), do: entry["reblog"] || entry

    @doc "What the home timeline holds, for a failure message: who posted each status, its URI, what it boosts, and the group it is filed in. A server that shows a post some other way than as a boost shows up here."
    def timeline_dump(%__MODULE__{} = client) do
      case home_timeline(client, limit: 40) do
        {:ok, statuses} ->
          statuses
          |> Enum.map(
            &%{
              by: get_in(&1, ["account", "acct"]),
              uri: &1["uri"],
              boosts: get_in(&1, ["reblog", "uri"]),
              group: get_in(&1, ["group", "acct"])
            }
          )
          |> inspect(limit: :infinity)

        other ->
          "(could not read the timeline: #{inspect(other)})"
      end
    end

    @doc "The statuses of an account, newest first. Options: `:limit` (default 40)."
    def account_statuses(%__MODULE__{} = client, account_id, opts \\ []),
      do: get(client, "/api/v1/accounts/#{account_id}/statuses", limit: opts[:limit] || 40)

    def status(%__MODULE__{} = client, status_id),
      do: get(client, "/api/v1/statuses/#{status_id}")

    def status_context(%__MODULE__{} = client, status_id),
      do: get(client, "/api/v1/statuses/#{status_id}/context")

    @doc """
    Finds the status for a post's `uri` (its ActivityPub id), making the server fetch it from its home if it does not know it yet (`resolve=true`). Another status the search returns along with it is not taken for it: no match is `{:error, :not_found}`.
    """
    def resolve_status(%__MODULE__{} = client, uri) do
      with {:ok, %{"statuses" => statuses}} <-
             get(client, "/api/v2/search", q: uri, resolve: true, type: "statuses", limit: 5) do
        case Enum.find(statuses, &(&1["uri"] == uri or &1["url"] == uri)) do
          nil -> {:error, :not_found}
          status -> {:ok, status}
        end
      end
    end

    @doc """
    Posts a status. Options: `:in_reply_to_id`, `:visibility` (default `"public"`), `:spoiler_text`, `:quoted_status_id` and `:quote_approval_policy` (`"public"`, `"followers"` or `"nobody"`; both are for Mastodon 4.5+ quotes).
    """
    def post_status(%__MODULE__{} = client, text, opts \\ []) do
      body =
        %{status: text, visibility: opts[:visibility] || "public"}
        |> put_unless_nil(:in_reply_to_id, opts[:in_reply_to_id])
        |> put_unless_nil(:spoiler_text, opts[:spoiler_text])
        |> put_unless_nil(:quoted_status_id, opts[:quoted_status_id])
        |> put_unless_nil(:quote_approval_policy, opts[:quote_approval_policy])

      post(client, "/api/v1/statuses", body)
    end

    @doc "Removes the account's own status from the status that quotes it (Mastodon 4.5+), by both statuses' ids on this server."
    def revoke_quote(%__MODULE__{} = client, status_id, quoting_status_id),
      do: post(client, "/api/v1/statuses/#{status_id}/quotes/#{quoting_status_id}/revoke")

    def delete_status(%__MODULE__{} = client, status_id),
      do: request(client, :delete, "/api/v1/statuses/#{status_id}", "", [])

    defp get(client, path, params \\ []), do: request(client, :get, path, "", params)

    defp post(client, path, body \\ %{}), do: request(client, :post, path, body, [])

    defp request(client, method, path, body, params) do
      body = if is_map(body), do: Jason.encode!(body), else: body

      headers = [
        {"authorization", "Bearer #{client.token}"},
        {"accept", "application/json"},
        {"content-type", "application/json"}
      ]

      case HTTP.request(method, client.base <> path, body, headers, params: params) do
        {:ok, %{status: status, body: response}} when status in 200..299 ->
          {:ok, decode(response)}

        {:ok, %{status: status, body: response}} ->
          {:error, {status, decode(response)}}

        {:error, reason} ->
          {:error, reason}
      end
    end

    defp decode(body) when is_binary(body) do
      case Jason.decode(body) do
        {:ok, decoded} -> decoded
        _ -> body
      end
    end

    defp decode(body), do: body

    defp put_unless_nil(map, _key, nil), do: map
    defp put_unless_nil(map, key, value), do: Map.put(map, key, value)

    defp blank?(value), do: value in [nil, ""]
  end
end
