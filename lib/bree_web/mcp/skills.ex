defmodule BreeWeb.MCP.Skills do
  @moduledoc """
  Bree's procedures as MCP skills (the `io.modelcontextprotocol/skills`
  extension, SEP-2640), for harnesses that load skills from a server. Each
  procedure is `skill://<name>/SKILL.md` plus its supporting files, read with
  `resources/read`. Claude Code discovers server skills only over MCP
  2026-07-28, which the core doesn't speak yet (ADR 0013); every harness
  reaches the same procedures through `bree_help`.
  """

  alias Bree.Catalog.Procedures

  @extension "io.modelcontextprotocol/skills"
  @ttl_ms 300_000

  def capability, do: %{@extension => %{}}

  @doc "`skills/list`: every skill, each with its complete manifest."
  def list, do: cached(%{skills: Enum.map(Procedures.names(), &entry/1)})

  @doc "`skills/get`: one skill's entry, by its SKILL.md's URI."
  def get(uri) do
    case parse(uri) do
      {:ok, name, "SKILL.md"} -> {:ok, cached(%{skill: entry(name)})}
      {:ok, _name, _path} -> {:error, "Not a skill: #{uri} isn't a SKILL.md"}
      error -> error
    end
  end

  @doc "`resources/read`: a skill file's content."
  def read(uri) do
    with {:ok, name, path} <- parse(uri) do
      {:ok,
       cached(%{
         contents: [%{uri: uri, mimeType: mime(path), text: Procedures.file(name, path)}]
       })}
    end
  end

  @doc "`resources/list`: every skill file, as resources."
  def resources do
    for name <- Procedures.names(), {path, _} <- Enum.sort(Procedures.files(name)) do
      %{uri: uri(name, path), name: "#{name}/#{path}", mimeType: mime(path)}
    end
  end

  defp entry(name) do
    %{
      uri: uri(name, "SKILL.md"),
      frontmatter: Procedures.frontmatter(name),
      resources:
        for {path, content} <- Enum.sort(Procedures.files(name)) do
          %{
            uri: uri(name, path),
            digest: "sha256:" <> Base.encode16(:crypto.hash(:sha256, content), case: :lower),
            size: byte_size(content)
          }
        end
    }
  end

  defp parse("skill://" <> rest) do
    with [name, path] <- String.split(rest, "/", parts: 2),
         content when is_binary(content) <- Procedures.file(name, path) do
      {:ok, name, path}
    else
      _ -> {:error, "Unknown skill resource: skill://" <> rest}
    end
  end

  defp parse(uri), do: {:error, "Unknown resource: #{uri}"}

  defp uri(name, path), do: "skill://#{name}/#{path}"

  defp mime(path) do
    if String.ends_with?(path, ".md"), do: "text/markdown", else: "text/plain"
  end

  defp cached(result),
    do: Map.merge(result, %{resultType: "complete", ttlMs: @ttl_ms, cacheScope: "public"})
end
