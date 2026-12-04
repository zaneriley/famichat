defmodule Famichat.DataRetentionTest do
  @moduledoc """
  Every database column has a retention class in `docs/data-retention.yml`
  (ADR 014). A new column without a class fails here.
  """
  use Famichat.DataCase, async: true

  @inventory "../docs/data-retention.yml"

  defp inventory do
    {:ok, _} = Application.ensure_all_started(:yamerl)

    [doc] =
      :yamerl_constr.file(String.to_charlist(@inventory),
        detailed_constr: false
      )

    to_term(doc)
  end

  defp to_term([{_k, _v} | _] = proplist),
    do: Map.new(proplist, fn {k, v} -> {to_string(k), to_term(v)} end)

  defp to_term([]), do: []

  defp to_term(list) when is_list(list),
    do:
      if(Enum.all?(list, &is_integer/1),
        do: List.to_string(list),
        else: Enum.map(list, &to_term/1)
      )

  defp to_term(v), do: v

  @doc false
  def classified(inv) do
    for {table, spec} <- inv["tables"], into: %{} do
      {table, {spec["class"], spec["columns"] || %{}, spec["all"] || []}}
    end
  end

  @doc false
  def problems(inv, db_columns) do
    tables = classified(inv)

    Enum.uniq(
      unclassified(tables, db_columns) ++
        stale_columns(tables, db_columns) ++
        stale_tables(tables, db_columns) ++
        bad_classes(tables, Map.keys(inv["classes"]))
    )
  end

  defp unclassified(tables, db_columns) do
    for {table, column} <- db_columns,
        not Map.has_key?(tables, table) or
          column not in elem(tables[table], 2) do
      "#{table}.#{column} has no retention class (add it to docs/data-retention.yml)"
    end
  end

  defp stale_columns(tables, db_columns) do
    for {table, {_class, cols, all}} <- tables,
        column <- Enum.uniq(Map.keys(cols) ++ all),
        {table, column} not in db_columns do
      "docs/data-retention.yml names #{table}.#{column}, which does not exist"
    end
  end

  defp stale_tables(tables, db_columns) do
    for {table, _} <- tables,
        not Enum.any?(db_columns, &(elem(&1, 0) == table)) do
      "docs/data-retention.yml names table #{table}, which does not exist"
    end
  end

  defp bad_classes(tables, classes) do
    for {table, {class, cols, _all}} <- tables,
        c <- [class | Map.values(cols)],
        c not in classes do
      "#{table} uses unknown class #{inspect(c)}"
    end
  end

  defp db_columns do
    %{rows: rows} =
      Repo.query!("""
      SELECT table_name, column_name FROM information_schema.columns
      WHERE table_schema = 'public'
      """)

    Enum.map(rows, fn [t, c] -> {t, c} end)
  end

  @tag req: "RET-04"
  test "every column in the database has a retention class, and every entry exists" do
    assert problems(inventory(), db_columns()) == []
  end

  @doc false
  def email_columns(db_columns) do
    for {table, column} <- db_columns,
        String.contains?(String.downcase(column), "email") do
      "#{table}.#{column}"
    end
  end

  # Decision 2026-12-04 (Z): drop stored email. No table keeps an email
  # address, a hash of one, or its ciphertext; a column named for one fails.
  test "no column in any table is named for an email address" do
    assert email_columns(db_columns()) == []
  end

  describe "the check itself" do
    test "finds a column named for an email address" do
      columns = [{"users", "id"}, {"invites", "invitee_Email_hash"}]
      assert email_columns(columns) == ["invites.invitee_Email_hash"]
    end

    test "finds a new column in a known table" do
      inv = %{
        "classes" => %{"account" => %{}},
        "tables" => %{"users" => %{"class" => "account", "all" => ["id"]}}
      }

      # lexicon:allow last_seen a column ADR 014 forbids, used as the control
      columns = [{"users", "id"}, {"users", "last_seen_at"}]
      assert [problem] = problems(inv, columns)

      # lexicon:allow last_seen a column ADR 014 forbids, used as the control
      assert problem =~ "users.last_seen_at has no retention class"
    end

    test "finds a new table with no class" do
      inv = %{
        "classes" => %{"account" => %{}},
        "tables" => %{"users" => %{"class" => "account", "all" => ["id"]}}
      }

      assert [problem] =
               problems(inv, [
                 {"users", "id"},
                 {"push_subscriptions", "endpoint"}
               ])

      assert problem =~ "push_subscriptions.endpoint has no retention class"
    end

    test "finds an entry for a column that was dropped" do
      inv = %{
        "classes" => %{"account" => %{}},
        "tables" => %{
          "users" => %{
            "class" => "account",
            "all" => ["id"],
            "columns" => %{"ip" => "account"}
          }
        }
      }

      assert [problem] = problems(inv, [{"users", "id"}])
      assert problem =~ "users.ip, which does not exist"
    end

    test "finds an unknown class" do
      inv = %{
        "classes" => %{"account" => %{}},
        "tables" => %{"users" => %{"class" => "forever", "all" => ["id"]}}
      }

      assert [problem] = problems(inv, [{"users", "id"}])
      assert problem =~ "unknown class"
    end
  end
end
