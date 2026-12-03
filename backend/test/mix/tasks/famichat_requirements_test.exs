defmodule Mix.Tasks.Famichat.RequirementsTest do
  use ExUnit.Case, async: true

  alias Mix.Tasks.Famichat.Requirements

  defp req(id, status), do: %{id: id, status: status}

  describe "claimed_ids/1" do
    test "reads tag, moduletag and describetag, one id or a list" do
      source = """
      @moduletag req: "CNV-01"
      @describetag req: ["MSG-01", "MSG-02"]
      @tag req: [
             "MSG-03",
             "MSG-04"
           ]
      @tag :slow
      """

      assert Requirements.claimed_ids(source) ==
               ~w(CNV-01 MSG-01 MSG-02 MSG-03 MSG-04)
    end

    test "ignores ids that are not in a req tag" do
      assert Requirements.claimed_ids(~s(# see "MSG-07"\n@tag :req)) == []
    end
  end

  describe "check/2" do
    test "passes when every built requirement has a test" do
      reqs = [
        req("MSG-01", "done"),
        req("MSG-02", "partial"),
        req("MSG-03", "missing")
      ]

      claims = %{"MSG-01" => ["a.exs"], "MSG-02" => ["b.exs"]}

      assert {:ok, summary} = Requirements.check(reqs, claims)
      assert summary =~ "3 in the register, 2 built"
    end

    test "fails when a done requirement has no test" do
      assert {:error, [problem]} =
               Requirements.check([req("MSG-01", "done")], %{})

      assert problem =~ "MSG-01 is done but no test"
    end

    test "fails when a partial requirement has no test" do
      assert {:error, [problem]} =
               Requirements.check([req("MSG-02", "partial")], %{})

      assert problem =~ "MSG-02 is partial"
    end

    test "missing and later requirements need no test" do
      reqs = [req("MSG-03", "missing"), req("LTR-01", "later")]
      assert {:ok, _} = Requirements.check(reqs, %{})
    end

    test "fails when a test names an id that is not in the register" do
      assert {:error, [problem]} =
               Requirements.check([req("MSG-01", "missing")], %{
                 "MSG-99" => ["x_test.exs"]
               })

      assert problem =~ ~s("MSG-99", which is not in the register: x_test.exs)
    end

    test "fails on a duplicate id, a bad id and an unknown status" do
      reqs = [
        req("MSG-01", "missing"),
        req("MSG-01", "missing"),
        req("msg-2", "missing"),
        req("MSG-03", "shipped")
      ]

      assert {:error, problems} = Requirements.check(reqs, %{})
      assert Enum.any?(problems, &(&1 =~ "appears twice"))
      assert Enum.any?(problems, &(&1 =~ "bad id"))
      assert Enum.any?(problems, &(&1 =~ "unknown status"))
    end
  end

  describe "the real register" do
    test "loads and is well formed" do
      reqs = Requirements.load_register!("../docs/requirements.yml")
      assert length(reqs) > 60

      assert {:ok, _} =
               Requirements.check(reqs, Map.new(reqs, &{&1.id, ["any"]}))
    end
  end
end
