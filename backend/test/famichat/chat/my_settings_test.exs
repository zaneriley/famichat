defmodule Famichat.Chat.MySettingsTest do
  @moduledoc """
  A person's own settings on a conversation (CNV-06): archive (CNV-08),
  mute with an end time (CNV-09) and pin (CNV-10). The property runs random
  settings changes, sends, expired mutes, a member who comes and goes, and
  writes by the wrong person, against a model, and compares every person's
  settings after each step. `SettingsConcurrencyTest` races a mute against a
  send without the sandbox.
  """
  use Famichat.DataCase, async: true
  use ExUnitProperties

  import Ecto.Query

  alias Famichat.Chat.{
    ConversationMember,
    ConversationService,
    Membership,
    MessageService
  }

  alias Famichat.ChatFixtures

  setup do
    family = ChatFixtures.family_fixture()

    [ann, ben, cat] =
      for _ <- 1..3, do: ChatFixtures.user_fixture(%{family_id: family.id})

    {:ok, group} =
      ConversationService.create_group(ann.id, family.id, "G", [ben.id])

    %{ann: ann, ben: ben, cat: cat, group: group}
  end

  defp later, do: DateTime.add(DateTime.utc_now(), 3600)

  defp settings(group, person) do
    Repo.one!(
      from m in ConversationMember,
        where: m.conversation_id == ^group.id and m.user_id == ^person.id
    )
    |> ConversationMember.settings()
  end

  defp send_plain(group, sender) do
    {:ok, _} =
      MessageService.send_message(%{
        conversation_id: group.id,
        sender_id: sender.id,
        content: "hi"
      })
  end

  # Runs one statement as `actor` in a savepoint and rolls it back, so that a
  # refused statement does not end the test's transaction.
  defp in_rollback(actor, sql, params) do
    {:error, result} =
      Repo.transaction(fn ->
        if actor,
          do:
            Repo.query!("SELECT set_config('famichat.actor', $1, true)", [
              actor
            ])

        Repo.rollback(Repo.query(sql, params))
      end)

    result
  end

  # Writes `muted_until` one second in the past, as `person`: a mute that
  # has ended. The service refuses a past end time, the database does not.
  defp expire_mute(group, person) do
    Membership.acting(person.id, fn ->
      Repo.query(
        "UPDATE conversation_members SET muted_until = now() - interval '1 second' WHERE conversation_id = $1 AND user_id = $2",
        [Ecto.UUID.dump!(group.id), Ecto.UUID.dump!(person.id)]
      )
    end)
  end

  describe "changing my settings" do
    @tag req: "CNV-06"
    test "a new member has no settings", %{ann: ann, group: group} do
      assert settings(group, ann) ==
               %{archived: false, pinned: false, muted_until: nil}
    end

    @tag req: ["CNV-08", "CNV-10"]
    test "archive takes the pin off and a pin takes the archive off",
         %{ann: ann, ben: ben, group: group} do
      assert {:ok, _} =
               Membership.update_settings(ann.id, group.id, %{pinned: true})

      assert {:ok, _} =
               Membership.update_settings(ann.id, group.id, %{
                 "archived" => "true"
               })

      assert %{archived: true, pinned: false} = settings(group, ann)

      assert {:ok, _} =
               Membership.update_settings(ann.id, group.id, %{pinned: true})

      assert %{archived: false, pinned: true} = settings(group, ann)

      assert {:error, :invalid} =
               Membership.update_settings(ann.id, group.id, %{
                 archived: true,
                 pinned: true
               })

      assert settings(group, ben) ==
               %{archived: false, pinned: false, muted_until: nil}
    end

    @tag req: "CNV-09"
    test "a mute needs an end time later than now; nil unmutes",
         %{ann: ann, group: group} do
      until = later()

      assert {:ok, _} =
               Membership.update_settings(ann.id, group.id, %{
                 muted_until: until
               })

      assert settings(group, ann).muted_until == until

      past = DateTime.add(DateTime.utc_now(), -1)

      for bad <- [past, "soon", 7] do
        assert {:error, :invalid} =
                 Membership.update_settings(ann.id, group.id, %{
                   muted_until: bad
                 })
      end

      assert {:ok, _} =
               Membership.update_settings(ann.id, group.id, %{
                 "muted_until" => nil
               })

      assert settings(group, ann).muted_until == nil
    end

    @tag req: "CNV-09"
    test "a mute that has ended reads as no mute", %{ann: ann, group: group} do
      {:ok, _} =
        Membership.update_settings(ann.id, group.id, %{muted_until: later()})

      {:ok, _} = expire_mute(group, ann)
      assert settings(group, ann).muted_until == nil
    end

    @tag req: "CNV-06"
    test "a person outside the conversation changes nothing",
         %{cat: cat, group: group} do
      assert {:error, :not_found} =
               Membership.update_settings(cat.id, group.id, %{pinned: true})

      assert {:error, :not_found} =
               Membership.update_settings(cat.id, "nope", %{pinned: true})

      assert {:error, :invalid} =
               Membership.update_settings(cat.id, group.id, "pinned")
    end

    @tag req: "CNV-06"
    test "a closed group still takes my settings", %{ann: ann, group: group} do
      {:ok, _} = ConversationService.close_group(ann.id, group.id)

      assert {:ok, _} =
               Membership.update_settings(ann.id, group.id, %{archived: true})
    end

    @tag req: "CNV-06"
    test "settings go with the member row", %{ann: ann, cat: cat, group: group} do
      {:ok, _} = Membership.add(ann.id, group.id, cat.id)
      {:ok, _} = Membership.update_settings(cat.id, group.id, %{pinned: true})
      :ok = Membership.remove(ann.id, group.id, cat.id)
      {:ok, _} = Membership.add(ann.id, group.id, cat.id)

      assert settings(group, cat) ==
               %{archived: false, pinned: false, muted_until: nil}
    end
  end

  describe "a new message unarchives (CNV-08)" do
    @tag req: ["CNV-08", "CNV-09"]
    test "for every member who has not muted the conversation",
         %{ann: ann, ben: ben, cat: cat, group: group} do
      {:ok, _} = Membership.add(ann.id, group.id, cat.id)

      for person <- [ann, ben, cat] do
        {:ok, _} =
          Membership.update_settings(person.id, group.id, %{archived: true})
      end

      {:ok, _} =
        Membership.update_settings(ben.id, group.id, %{muted_until: later()})

      {:ok, _} =
        Membership.update_settings(cat.id, group.id, %{muted_until: later()})

      {:ok, _} = expire_mute(group, cat)

      send_plain(group, ann)

      assert settings(group, ann).archived == false
      assert settings(group, ben).archived == true
      assert settings(group, cat).archived == false
    end

    @tag req: "CNV-08"
    test "a system row does not unarchive",
         %{ann: ann, ben: ben, cat: cat, group: group} do
      {:ok, _} =
        Membership.update_settings(ben.id, group.id, %{archived: true})

      {:ok, _} = Membership.add(ann.id, group.id, cat.id)
      {:ok, _} = ConversationService.rename_group(ann.id, group.id, "H")

      assert settings(group, ben).archived == true
    end
  end

  describe "the database" do
    @tag req: "CNV-06"
    test "refuses a change to my settings by anyone else or by no one",
         %{ann: ann, ben: ben, group: group} do
      id = Ecto.UUID.dump!(group.id)
      ben_id = Ecto.UUID.dump!(ben.id)

      for set <- ["pinned = true", "archived = true", "muted_until = now()"],
          actor <- [ann.id, nil] do
        assert {:error,
                %Postgrex.Error{
                  postgres: %{constraint: "conversation_members_own_settings"}
                }} =
                 in_rollback(
                   actor,
                   "UPDATE conversation_members SET #{set} WHERE conversation_id = $1 AND user_id = $2",
                   [id, ben_id]
                 ),
               "#{set} as #{inspect(actor)}"
      end

      assert {:ok, _} =
               in_rollback(
                 ben.id,
                 "UPDATE conversation_members SET pinned = true WHERE conversation_id = $1 AND user_id = $2",
                 [id, ben_id]
               )
    end

    @tag req: "CNV-08"
    test "lets anyone unarchive, and refuses archived and pinned together",
         %{ann: ann, ben: ben, group: group} do
      {:ok, _} =
        Membership.update_settings(ben.id, group.id, %{archived: true})

      id = Ecto.UUID.dump!(group.id)
      ben_id = Ecto.UUID.dump!(ben.id)

      assert {:ok, _} =
               in_rollback(
                 ann.id,
                 "UPDATE conversation_members SET archived = false WHERE conversation_id = $1 AND user_id = $2",
                 [id, ben_id]
               )

      assert {:error,
              %Postgrex.Error{
                postgres: %{
                  constraint: "conversation_members_archived_or_pinned"
                }
              }} =
               in_rollback(
                 ben.id,
                 "UPDATE conversation_members SET pinned = true WHERE conversation_id = $1 AND user_id = $2",
                 [id, ben_id]
               )
    end
  end

  # -- Property -----------------------------------------------------------
  #
  # People 0 (admin) and 1 are members throughout; person 2 comes and goes.
  # `intrude` flips a person's pin straight in the table, as another person
  # or as themself.

  defp operation do
    person = integer(0..2)

    one_of([
      tuple({constant(:set), person, settings_change()}),
      tuple({constant(:expire_mute), person}),
      tuple({constant(:send), integer(0..1)}),
      tuple({constant(:toggle_two)}),
      tuple({constant(:intrude), person, person})
    ])
  end

  # Each key is left out or given any value, wrong types included.
  defp settings_change do
    value = one_of([constant(:absent), boolean(), member_of([:later, nil])])

    map(tuple({value, value, value}), fn {archived, pinned, muted_until} ->
      [archived: archived, pinned: pinned, muted_until: muted_until]
      |> Enum.reject(fn {_key, v} -> v == :absent end)
      |> Map.new()
    end)
  end

  defp concrete(change) do
    Map.new(change, fn
      {key, :later} -> {key, later()}
      pair -> pair
    end)
  end

  @fresh %{archived: false, pinned: false, mute: :none}

  defp expect(model, {:set, p, change}) do
    cond do
      not Map.has_key?(model, p) ->
        {{:error, :not_found}, model}

      not valid?(change) ->
        {{:error, :invalid}, model}

      true ->
        {:ok, Map.update!(model, p, &apply_change(&1, change))}
    end
  end

  defp expect(model, {:expire_mute, p}) do
    if Map.has_key?(model, p),
      do: {:ok, Map.update!(model, p, &%{&1 | mute: :ended})},
      else: {:ok, model}
  end

  defp expect(model, {:send, _p}) do
    {:ok,
     Map.new(model, fn
       {p, %{mute: :active} = s} -> {p, s}
       {p, s} -> {p, %{s | archived: false}}
     end)}
  end

  defp expect(model, {:toggle_two}) do
    if Map.has_key?(model, 2),
      do: {:ok, Map.delete(model, 2)},
      else: {:ok, Map.put(model, 2, @fresh)}
  end

  defp expect(model, {:intrude, p, q}) do
    cond do
      not Map.has_key?(model, q) ->
        {:ok, model}

      p == q ->
        {:ok,
         Map.update!(model, q, &%{&1 | pinned: not &1.pinned, archived: false})}

      true ->
        {:refused, model}
    end
  end

  defp valid?(change) do
    Enum.all?(change, fn
      {:archived, v} -> is_boolean(v)
      {:pinned, v} -> is_boolean(v)
      {:muted_until, v} -> v in [:later, nil]
    end) and not (change[:archived] == true and change[:pinned] == true)
  end

  defp apply_change(s, change) do
    s =
      case change do
        %{muted_until: :later} -> %{s | mute: :active}
        %{muted_until: nil} -> %{s | mute: :none}
        _ -> s
      end

    s = Map.merge(s, Map.take(change, [:archived, :pinned]))

    cond do
      not (s.archived and s.pinned) -> s
      Map.has_key?(change, :archived) -> %{s | pinned: false}
      true -> %{s | archived: false}
    end
  end

  defp run(world, {:set, p, change}) do
    case Membership.update_settings(
           person(world, p).id,
           world.group.id,
           concrete(change)
         ) do
      {:ok, _} -> :ok
      error -> error
    end
  end

  defp run(world, {:expire_mute, p}) do
    {:ok, _} = expire_mute(world.group, person(world, p))
    :ok
  end

  defp run(world, {:send, p}) do
    send_plain(world.group, person(world, p))
    :ok
  end

  defp run(world, {:toggle_two}) do
    two = person(world, 2).id
    admin = person(world, 0).id

    case Membership.add(admin, world.group.id, two) do
      {:ok, _} -> :ok
      {:error, :already_member} -> Membership.remove(admin, world.group.id, two)
    end
  end

  defp run(world, {:intrude, p, q}) do
    case in_rollback_kept(
           person(world, p).id,
           "UPDATE conversation_members SET pinned = NOT pinned, archived = false WHERE conversation_id = $1 AND user_id = $2",
           [
             Ecto.UUID.dump!(world.group.id),
             Ecto.UUID.dump!(person(world, q).id)
           ]
         ) do
      {:ok, _} ->
        :ok

      {:error,
       %Postgrex.Error{
         postgres: %{constraint: "conversation_members_own_settings"}
       }} ->
        :refused
    end
  end

  # Like `in_rollback/3`, but a statement that succeeds is kept.
  defp in_rollback_kept(actor, sql, params) do
    Repo.transaction(fn ->
      Repo.query!("SELECT set_config('famichat.actor', $1, true)", [actor])

      case Repo.query(sql, params) do
        {:ok, result} -> result
        {:error, error} -> Repo.rollback(error)
      end
    end)
  end

  defp person(world, p), do: elem(world.people, p)

  defp observed(world, model) do
    for p <- 0..2, Map.has_key?(model, p), into: %{} do
      member =
        Repo.one!(
          from m in ConversationMember,
            where:
              m.conversation_id == ^world.group.id and
                m.user_id == ^person(world, p).id
        )

      mute =
        cond do
          member.muted_until == nil -> :none
          ConversationMember.muted?(member, DateTime.utc_now()) -> :active
          true -> :ended
        end

      {p, %{archived: member.archived, pinned: member.pinned, mute: mute}}
    end
  end

  # An ended mute and no mute read the same.
  defp normal(model) do
    Map.new(model, fn
      {p, %{mute: :ended} = s} -> {p, %{s | mute: :none}}
      pair -> pair
    end)
  end

  @tag req: ["CNV-06", "CNV-08", "CNV-09", "CNV-10"]
  property "each person's settings follow the rules, whatever happens" do
    check all(ops <- list_of(operation(), max_length: 30), max_runs: 50) do
      family = ChatFixtures.family_fixture()

      people =
        for(_ <- 0..2, do: ChatFixtures.user_fixture(%{family_id: family.id}))
        |> List.to_tuple()

      {:ok, group} =
        ConversationService.create_group(
          elem(people, 0).id,
          family.id,
          "G",
          [elem(people, 1).id]
        )

      world = %{people: people, group: group}

      Enum.reduce(ops, %{0 => @fresh, 1 => @fresh}, fn op, before ->
        {expected, model} = expect(before, op)
        assert run(world, op) == expected, inspect(op)
        assert normal(observed(world, model)) == normal(model), inspect(op)
        model
      end)
    end
  end
end
