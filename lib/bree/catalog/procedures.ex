defmodule Bree.Catalog.Procedures do
  @moduledoc """
  Bree's procedures: multi-step know-how, one directory each under
  `priv/skills/<name>/`, a `SKILL.md` with `name` and `description`
  frontmatter, and any supporting files (ADR 0013). The core serves them as
  skills over MCP to harnesses that load skills from a server, and as
  `procedure` entries in the catalog, through `bree_help`, to every harness.
  """

  alias Bree.Catalog.Entry

  @root "priv/skills"
  @paths Path.wildcard(Path.join(@root, "*/**")) |> Enum.reject(&File.dir?/1) |> Enum.sort()
  for path <- @paths, do: @external_resource(path)
  @external_resource @root

  @skills (for dir <- Path.wildcard(Path.join(@root, "*")), File.dir?(dir) do
             name = Path.basename(dir)

             files =
               for p <- @paths, String.starts_with?(p, dir <> "/"), do: Path.relative_to(p, dir)

             {name, Map.new(files, fn rel -> {rel, File.read!(Path.join(dir, rel))} end)}
           end)
          |> Map.new()

  @doc "Every skill's name."
  def names, do: @skills |> Map.keys() |> Enum.sort()

  @doc "A skill's files, `%{relative_path => content}`, `SKILL.md` among them; nil when there's no such skill."
  def files(name), do: Map.get(@skills, name)

  @doc "A skill's file, or nil."
  def file(name, path), do: get_in(@skills, [name, path])

  @doc "A SKILL.md's frontmatter, as a string map, and its body."
  def parse(skill_md) do
    case String.split(skill_md, ~r/^---\s*$/m, parts: 3) do
      ["", front, body] ->
        meta =
          for line <- String.split(front, "\n"),
              [k, v] <- [String.split(line, ":", parts: 2)],
              into: %{},
              do: {String.trim(k), String.trim(v)}

        {meta, String.trim(body)}

      _ ->
        {%{}, String.trim(skill_md)}
    end
  end

  @doc "A skill's frontmatter."
  def frontmatter(name), do: name |> file("SKILL.md") |> parse() |> elem(0)

  @doc "The procedures, as catalog entries."
  def entries do
    for name <- names() do
      {meta, body} = parse(file(name, "SKILL.md"))

      %Entry{
        id: name,
        type: :procedure,
        section: :procedures,
        title: String.replace(name, "-", " "),
        what: meta["description"],
        steps: body,
        files: files(name) |> Map.keys() |> Enum.reject(&(&1 == "SKILL.md")) |> Enum.sort(),
        agents: [:front, :task, :run],
        keywords: String.split(name, "-")
      }
    end
  end
end
