defmodule Bree.Runtimes.Spec do
  @moduledoc """
  The install's sandbox spec: an actor template, without metadata, in the
  proto's JSON form (`config :bree, Bree.Runtimes, spec_file: ...`). Each
  organization gets a copy named after the spec's digest.
  """
  alias Substrate.Ateapi.V1.ActorTemplate

  @spec current() ::
          {:ok, %{template: ActorTemplate.t(), digest: String.t(), name: String.t()}}
          | {:error, String.t()}
  def current do
    path = Application.fetch_env!(:bree, Bree.Runtimes)[:spec_file]

    with {:ok, json} <- read(path),
         {:ok, template} <- decode(json, path) do
      digest = :crypto.hash(:sha256, json) |> Base.encode16(case: :lower)
      {:ok, %{template: template, digest: digest, name: "sandbox-" <> binary_part(digest, 0, 12)}}
    end
  end

  defp read(path) do
    case File.read(path) do
      {:ok, json} ->
        {:ok, json}

      {:error, reason} ->
        {:error, "the sandbox spec #{path} can't be read: #{:file.format_error(reason)}"}
    end
  end

  defp decode(json, path) do
    case Protobuf.JSON.decode(json, ActorTemplate) do
      {:ok, template} ->
        {:ok, template}

      {:error, e} ->
        {:error, "the sandbox spec #{path} isn't a valid actor template: #{Exception.message(e)}"}
    end
  end
end
