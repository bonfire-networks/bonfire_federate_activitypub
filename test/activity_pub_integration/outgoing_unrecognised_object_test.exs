defmodule Bonfire.Federate.ActivityPub.OutgoingUnrecognisedObjectTest do
  @moduledoc """
  An object the AP publisher does not recognise is reported through `err/2` (an `{:error, _}` outside of the test env, where `err/2` raises its message), not a crash of the report itself (a `FunctionClauseError` from swapped arguments).
  """
  use Bonfire.Federate.ActivityPub.DataCase, async: false

  alias Bonfire.Federate.ActivityPub.Outgoing

  test "an object that is not a struct is reported as unrecognised" do
    creator = fake_user!()

    assert_raise RuntimeError, "Unrecognised object for AP publisher", fn ->
      Outgoing.maybe_federate(creator, :create, "not a federatable object")
    end
  end
end
