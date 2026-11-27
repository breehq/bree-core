defmodule Bree.Builds.Template do
  @moduledoc """
  An environment build's actor template: the install's sandbox spec with the
  built image, the definition's capabilities and its resources, and a
  container beside the workspace for each image service (ADR 0021).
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

    %{
      spec
      | containers: [container | rest] ++ service_containers(runtime),
        resources: resources(spec.resources, workspace)
    }
  end

  @doc "The container name of an image service."
  def service_container(name), do: "service-" <> name

  defp service_containers(runtime) do
    for {name, %{"image" => image} = service} <- Enum.sort(runtime["services"] || %{}),
        is_binary(image) do
      %Api.Container{
        name: service_container(name),
        image: image,
        command: service["command"] || [],
        args: service["args"] || [],
        env: for({k, v} <- Enum.sort(service["env"] || %{}), do: %Api.EnvVar{name: k, value: v}),
        security_context:
          case service["capabilities"] do
            caps when is_list(caps) and caps != [] ->
              %Api.SecurityContext{capabilities: %Api.Capabilities{add: caps}}

            _ ->
              nil
          end
      }
    end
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
