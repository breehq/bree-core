defmodule Bree.Builds.Template do
  @moduledoc """
  An environment build's actor template: the install's sandbox spec with the
  built image, the definition's capabilities and its resources.
  """
  alias Substrate.Ateapi.V1, as: Api

  @base_capabilities ["NET_BIND_SERVICE"]

  def build(%Api.ActorTemplate{containers: [container | rest]} = spec, image, runtime) do
    workspace = runtime["workspace"] || %{}
    caps = Enum.uniq(@base_capabilities ++ (workspace["capabilities"] || []))

    container = %{
      container
      | image: image,
        security_context: %Api.SecurityContext{capabilities: %Api.Capabilities{add: caps}}
    }

    %{spec | containers: [container | rest], resources: resources(spec.resources, workspace)}
  end

  defp resources(current, workspace) do
    limits = (current && current.limits) || %Api.Resources{}

    limits = %{
      limits
      | cpu_millicores: workspace["cpu_millicores"] || limits.cpu_millicores,
        memory_bytes: workspace["memory_bytes"] || limits.memory_bytes
    }

    %Api.ResourceRequirements{limits: limits}
  end
end
