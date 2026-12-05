defmodule Bree.RepoTest do
  use Bree.DataCase, async: true

  setup do
    {:ok, org} =
      Bree.Fixtures.create_organization(%{name: "Repo", slug: "repo-test", atespace: "repo-test"})

    Repo.put_org(org.id)
    :ok
  end

  describe "after_commit/1" do
    test "runs at once outside a transaction" do
      Repo.after_commit(fn -> send(self(), :ran) end)
      assert_received :ran
    end

    test "waits for the transaction to commit, in order" do
      Repo.transact(fn ->
        Repo.after_commit(fn -> send(self(), :first) end)
        Repo.after_commit(fn -> send(self(), :second) end)
        refute_received :first
        {:ok, nil}
      end)

      assert {:messages, [:first, :second]} = Process.info(self(), :messages)
    end

    test "is dropped when the transaction rolls back" do
      Repo.transact(fn ->
        Repo.after_commit(fn -> send(self(), :ran) end)
        {:error, :no}
      end)

      refute_received :ran

      assert_raise RuntimeError, fn ->
        Repo.transact(fn ->
          Repo.after_commit(fn -> send(self(), :ran) end)
          raise "no"
        end)
      end

      refute_received :ran
      Repo.after_commit(fn -> send(self(), :later) end)
      assert_received :later
    end
  end
end
