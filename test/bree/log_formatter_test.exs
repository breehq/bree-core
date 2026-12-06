defmodule Bree.LogFormatterTest do
  use ExUnit.Case, async: true

  test "a line of JSON with listed correlation keys only" do
    line =
      Bree.LogFormatter.format(
        %{
          level: :info,
          msg: {:string, "build ready"},
          meta: %{
            time: 1_764_000_000_000_000,
            org_id: "o1",
            build_id: "b1",
            token: "secret",
            pid: self()
          }
        },
        %{}
      )
      |> IO.iodata_to_binary()

    assert String.ends_with?(line, "\n")
    decoded = Jason.decode!(line)

    assert %{
             "msg" => "build ready",
             "level" => "info",
             "org_id" => "o1",
             "build_id" => "b1",
             "service" => "bree-core",
             "node" => node
           } = decoded

    assert node == Atom.to_string(node())

    refute Map.has_key?(decoded, "token")
    refute Map.has_key?(decoded, "pid")
  end

  test "a message marked secret is withheld" do
    line =
      Bree.LogFormatter.format(
        %{level: :warning, msg: {:string, "code ABCD-EFGH"}, meta: %{secret: true}},
        %{}
      )
      |> IO.iodata_to_binary()

    refute line =~ "ABCD"
  end
end
