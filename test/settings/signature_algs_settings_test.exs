defmodule Bonfire.Federate.ActivityPub.SignatureAlgsSettingsTest do
  @moduledoc """
  The algorithms local actors sign HTTP requests with, most preferred first, are an instance setting an admin orders and turns on or off in the federation extension's settings. What's saved is the change to the built-in order (`http_signature_algs: [prefer: …, disabled: …]`), so what a later release adds to that order still takes its place.
  """
  use Bonfire.Federate.ActivityPub.ConnCase, async: false

  @moduletag :ui

  alias ActivityPub.Safety.HTTP.Signatures, as: SignaturesAdapter
  alias ActivityPub.Safety.Keys

  # the federation extension's own instance settings page
  @path "/settings/instance/bonfire_federate_activitypub"
  @used "#http_signature_algs_used"
  @not_used "#http_signature_algs_not_used"

  setup do
    account = fake_account!()
    admin = fake_admin!(account)

    # an instance setting is mirrored into the global app env, which the sandbox doesn't roll back
    previous =
      for key <- [:http_signature_algs, :pq_signature_level],
          do: {key, Application.get_env(:activity_pub, key)}

    # the built-in order, keeping the labels from config
    Application.put_env(
      :activity_pub,
      :http_signature_algs,
      Keyword.merge(previous[:http_signature_algs] || [], prefer: [], disabled: [])
    )

    Application.delete_env(:activity_pub, :pq_signature_level)

    on_exit(fn ->
      for {key, value} <- previous do
        if is_nil(value),
          do: Application.delete_env(:activity_pub, key),
          else: Application.put_env(:activity_pub, key, value)
      end
    end)

    {:ok, conn: conn(user: admin, account: account)}
  end

  defp saved, do: Application.get_env(:activity_pub, :http_signature_algs)

  # moves the item at `index` of "Used, in order" up one place
  defp move_up(session, index),
    do: click_button(session, "#{@used}-item-#{index} [data-role=move_up]", "")

  test "the built-in order is shown, with nothing turned off and nothing to add", %{conn: conn} do
    # the ML-DSA levels are listed only when OTP has ML-DSA
    built_in =
      if :mldsa44 in :crypto.supports(:public_keys),
        do: ["ML-DSA-44", "ML-DSA-65", "ML-DSA-87", "RSA", "Ed25519"],
        else: ["RSA", "Ed25519"]

    built_in
    |> Enum.with_index()
    |> Enum.reduce(conn |> visit(@path) |> wait_async(), fn {name, index}, session ->
      assert_has(session, "#{@used}-item-#{index}", text: name)
    end)
    |> refute_has("#{@used}-item-#{length(built_in)}")
    |> refute_has("#{@not_used} li")
    |> refute_has("#http_signature_algs form[phx-submit=add_item]")
    |> refute_has("#http_signature_algs [phx-click=remove_item]")
  end

  test "each algorithm is shown with its label from config", %{conn: conn} do
    Application.put_env(
      :activity_pub,
      :http_signature_algs,
      prefer: [],
      disabled: [],
      labels: %{"rsa-v1_5-sha256" => "RSA, as configured"}
    )

    conn
    |> visit(@path)
    |> wait_async()
    |> assert_has("#{@used} li", text: "RSA, as configured")
  end

  test "moving Ed25519 to the top signs with it first, saved as the one change", %{conn: conn} do
    last = length(SignaturesAdapter.signature_algs()) - 1

    Enum.reduce(last..1//-1, conn |> visit(@path) |> wait_async(), &move_up(&2, &1))
    |> assert_has("#{@used}-item-0", text: "Ed25519")

    assert hd(SignaturesAdapter.signature_algs()) == "ed25519"
    assert saved()[:prefer] == ["ed25519"]
    # saving keeps the rest of the config, eg. the labels
    assert saved()[:labels]["ed25519"]
  end

  test "turning an algorithm off moves it to the unused list, and back on to the end of the used one",
       %{conn: conn} do
    session =
      conn
      |> visit(@path)
      |> wait_async()
      |> within("#{@used}", &uncheck(&1, "Ed25519", exact: false))
      |> assert_has("#{@not_used} li", text: "Ed25519")
      |> refute_has("#{@not_used} [data-role=move_up]")

    assert "ed25519" not in SignaturesAdapter.signature_algs()
    assert saved()[:disabled] == ["ed25519"]

    session
    |> within("#{@not_used}", &check(&1, "Ed25519", exact: false))
    |> refute_has("#{@not_used} li")

    assert List.last(SignaturesAdapter.signature_algs()) == "ed25519"
    assert saved()[:disabled] == []
  end

  describe "with ML-DSA" do
    # OTP has ML-DSA only when the OpenSSL it was built against does (3.5 or later), and the ML-DSA levels are listed only then. The tag only when it lacks it: `--exclude skip` excludes on the tag being there, whatever its value.
    if :mldsa44 not in :crypto.supports(:public_keys), do: @describetag(:skip)

    test "the first ML-DSA level is the one keys are made at", %{conn: conn} do
      assert Keys.mldsa_level() == "ml-dsa-44"

      conn
      |> visit(@path)
      |> wait_async()
      |> move_up(1)
      |> assert_has("#{@used}-item-0", text: "ML-DSA-65")

      assert Keys.mldsa_level() == "ml-dsa-65"
      assert saved()[:prefer] == ["ml-dsa-65"]
    end

    test "a level turned off is not used, and the next one is", %{conn: conn} do
      conn
      |> visit(@path)
      |> wait_async()
      |> within("#{@used}", &uncheck(&1, "ML-DSA-44", exact: false))
      |> assert_has("#{@not_used} li", text: "ML-DSA-44")

      assert "ml-dsa-44" not in SignaturesAdapter.signature_algs()
      assert Keys.mldsa_level() == "ml-dsa-65"
    end

    test "a level picked before (pq_signature_level) shows first, and a change clears it", %{
      conn: conn
    } do
      Application.put_env(:activity_pub, :pq_signature_level, "ml-dsa-87")

      conn
      |> visit(@path)
      |> wait_async()
      |> assert_has("#{@used}-item-0", text: "ML-DSA-87")
      |> move_up(2)

      assert Application.get_env(:activity_pub, :pq_signature_level) == nil
      assert Enum.take(SignaturesAdapter.signature_algs(), 2) == ["ml-dsa-87", "ml-dsa-65"]
    end
  end
end
