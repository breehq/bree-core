defmodule Bree.Extensions.SourceDigest do
  @moduledoc """
  What names a version of an extension Bree built (ADR 0030): the files of
  its directory, `extensions/<name>/`; the repository's files every
  extension shares (the root `package.json`, `package-lock.json` and
  `tsconfig*.json`); the environment's definition; the SDK it reports; and
  its manifest. Files are named by path, mode and content, as the builder
  stored the build's source. A change to an extension's directory is a new
  version of that extension alone; a change to a shared file or the
  definition is a new version of every extension.
  """

  @rules "bree-extension-version-1"

  @doc "The build's source files, as the builder stored them."
  def entries(org_id, tree) do
    case Bree.Builder.source_entries(org_id, tree) do
      {:ok, entries} -> {:ok, entries}
      {:error, %{message: m}} -> {:error, "reading the build's source: #{m}"}
      {:error, e} -> {:error, "reading the build's source: #{inspect(e)}"}
    end
  end

  @doc "The digest of the extension `manifest` describes, in source `entries` built with `environment`."
  def digest(entries, environment, manifest) do
    name = manifest["name"]
    definition = ".bree/environments/#{environment}.yml"
    dir = "extensions/#{name}/"
    defined = Enum.filter(entries, &(&1["path"] == definition))
    own = Enum.filter(entries, &String.starts_with?(&1["path"], dir))

    cond do
      defined == [] ->
        {:error, "the source has no #{definition}"}

      own == [] ->
        {:error,
         "the source has no #{dir}: Bree finds each extension's files in a directory named after it"}

      true ->
        fields =
          [@rules, name, "sdk " <> sdk(manifest["sdk"]), "definition"] ++
            lines(defined) ++
            ["shared"] ++
            lines(Enum.filter(entries, &shared?(&1["path"]))) ++
            ["own"] ++ lines(own) ++ ["manifest", Bree.Extensions.canonical(manifest)]

        hash =
          :crypto.hash(:sha256, Enum.map(fields, &[Integer.to_string(byte_size(&1)), ":", &1]))
          |> Base.encode16(case: :lower)

        {:ok, "build:" <> hash}
    end
  end

  defp shared?(path),
    do: path in ["package.json", "package-lock.json"] or path =~ ~r/^tsconfig[^\/]*\.json$/

  defp lines(entries) do
    entries
    |> Enum.map(&"#{Integer.to_string(&1["mode"], 8)} #{&1["hash"]} #{&1["path"]}")
    |> Enum.sort()
  end

  defp sdk(%{"name" => n, "version" => v}), do: "#{n}@#{v}"
  defp sdk(nil), do: "none"
end
