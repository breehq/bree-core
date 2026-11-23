defmodule Substrate.Ateapi.V1.PbExtension do
  @moduledoc false

  use Protobuf, protoc_gen_elixir_version: "0.17.1"

  extend(Google.Protobuf.MessageOptions, :resource, 50000,
    optional: true,
    type: Substrate.Ateapi.V1.ResourceAnnotation
  )

  extend(Google.Protobuf.MethodOptions, :method, 50000,
    optional: true,
    type: Substrate.Ateapi.V1.MethodAnnotation
  )
end
