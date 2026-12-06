defmodule Bonfire.Federate.ActivityPub.OutgoingSubjectTest do
  @moduledoc "`AdapterUtils.ap_outgoing_subject/2`: who an outgoing object is published as, with what federation needs about them loaded."
  use Bonfire.Federate.ActivityPub.DataCase, async: true

  alias Bonfire.Federate.ActivityPub.AdapterUtils

  test "a given subject is the one used, with its actor type and locality loaded" do
    user = fake_user!()

    assert %{id: id} = subject = AdapterUtils.ap_outgoing_subject(user, %{})
    assert id == user.id
    assert Ecto.assoc_loaded?(subject.character.peered)
    assert Ecto.assoc_loaded?(subject.shared_user)
  end

  test "without a subject, the object's creator (here only its id) is used" do
    user = fake_user!()
    object = %{created: %{creator_id: user.id}}

    assert AdapterUtils.ap_outgoing_subject(nil, object) == user.id
  end

  test "without a subject or a creator, there is none" do
    assert AdapterUtils.ap_outgoing_subject(nil, %{}) == nil
  end
end
