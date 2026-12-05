defmodule Mix.Tasks.Famichat.RequirementsTest do
  use ExUnit.Case, async: true

  alias Mix.Tasks.Famichat.Requirements

  defp req(id, status), do: %{id: id, status: status}

  describe "rust_claimed_ids/1" do
    test "a req line right above a Rust test that asserts claims its ids" do
      source = """
      // Words about the test.
      // req: MSG-07, MSG-09
      #[test]
      fn edits() {
          assert_eq!(1, 1);
      }

          // req: MSG-06
          #[test]
          fn nested() {
              assert!(true);
          }
      """

      assert Requirements.rust_claimed_ids(source) == ~w(MSG-07 MSG-09 MSG-06)
    end

    test "a Rust test that asserts nothing, or a req line apart from a test, claims nothing" do
      source = """
      // req: MSG-01
      #[test]
      fn empty() {
          let _ = 1;
      }

      // req: MSG-02

      #[test]
      fn apart() {
          assert!(true);
      }

      // req: MSG-03
      fn not_a_test() {
          assert!(true);
      }
      """

      assert Requirements.rust_claimed_ids(source) == []
    end
  end

  describe "js_claimed_ids/1" do
    test "a req line right above an it() that expects claims its ids" do
      source = """
      describe("d", () => {
        // req: ATT-05, ATT-06
        it("shows", () => {
          expect(1).toBe(1);
        });
      });
      """

      assert Requirements.js_claimed_ids(source) == ~w(ATT-05 ATT-06)
    end

    test "an it() that expects nothing, or a req line apart from it(), claims nothing" do
      source = """
      // req: ATT-01
      it("empty", () => {
        const a = 1;
      });

      // req: ATT-02

      it("apart", () => {
        expect(1).toBe(1);
      });
      """

      assert Requirements.js_claimed_ids(source) == []
    end
  end

  describe "claimed_ids/1" do
    test "reads tag, moduletag and describetag, one id or a list" do
      source = """
      defmodule T do
        @moduletag req: "CNV-01"

        describe "d" do
          @describetag req: ["MSG-01", "MSG-02"]

          @tag req: [
                 "MSG-03",
                 "MSG-04"
               ]
          @tag :slow
          test "t" do
            assert 1 == 1
          end
        end
      end
      """

      assert Requirements.claimed_ids(source) ==
               ~w(CNV-01 MSG-01 MSG-02 MSG-03 MSG-04)
    end

    test "a tagged test that asserts nothing is not coverage" do
      source = """
      @tag req: "MSG-01"
      test "empty" do
        :ok
      end

      @tag req: "MSG-02"
      test "no body"
      """

      assert Requirements.claimed_ids(source) == []
    end

    test "a test CI excludes is not coverage" do
      # Built with interpolation so the CI count of known_failure tags (a
      # text search) does not count this fixture as a real one.
      excluded = :known_failure

      source = """
      @tag req: "MSG-01"
      @tag #{inspect(excluded)}
      test "a" do
        assert false
      end

      @tag req: "MSG-02"
      @tag pending: "later"
      test "b" do
        refute true
      end
      """

      assert Requirements.claimed_ids(source) == []
    end

    test "a tag applies to the next test only" do
      source = """
      @tag req: "MSG-01"
      test "a" do
        assert true
      end

      test "b" do
        assert true
      end
      """

      assert Requirements.claimed_ids(source) == ["MSG-01"]
    end

    test "an assertion inside a function of the same file counts" do
      source = """
      @tag req: "MSG-01"
      test "a" do
        check_it()
      end

      defp check_it, do: assert_receive(:x)
      """

      assert Requirements.claimed_ids(source) == ["MSG-01"]
    end

    test "ignores ids in comments and strings" do
      source = ~s|# @tag req: "MSG-07"\nx = "@tag req: \\"MSG-08\\""\n|
      assert Requirements.claimed_ids(source) == []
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
