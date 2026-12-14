defmodule Bree.Network.Presets do
  @moduledoc """
  Sets of hosts Bree maintains (ADR 0033). A baseline rule names a preset, so
  an organization gets Bree's changes to it with the next release. Presets
  pass TLS through: public reads need no credential, and clients with their own
  certificate stores (Java's, for one) work unchanged.
  """

  @presets %{
    "package-registries" => %{
      description:
        "Public package registries: npm (and Yarn's mirror of it), PyPI, RubyGems, crates.io, the Go module proxy and checksum database, and Maven Central",
      hosts: ~w(
        registry.npmjs.org registry.yarnpkg.com
        pypi.org files.pythonhosted.org
        rubygems.org index.rubygems.org
        crates.io index.crates.io static.crates.io
        proxy.golang.org sum.golang.org
        repo.maven.apache.org repo1.maven.org
      ),
      ports: [443],
      mode: "passthrough"
    }
  }

  @doc "Every preset's name."
  def names, do: @presets |> Map.keys() |> Enum.sort()

  @doc "A preset, or nil."
  def get(name), do: @presets[name]

  @doc "Every preset with its name, for listing."
  def all, do: for(name <- names(), do: Map.put(get(name), :name, name))
end
