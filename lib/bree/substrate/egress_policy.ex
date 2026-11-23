defmodule Bree.Substrate.EgressPolicy do
  @moduledoc """
  An actor's egress policy and the translation of its rules to and from the proto.

  Rules are plain maps with atom keys that mirror the proto's `EgressRule`
  messages field for field, in snake_case. Each rule has exactly one kind:

      %{http: %{hostnames: ["core.bree-dev.svc"], ports: [4100]}}

      %{https: %{
          hostnames: ["api.anthropic.com"],
          effects: %{replace_headers: [
            %{header: "x-api-key", credential_uri: "ate-secret://k8s.io/default/s/anthropic/api-key"},
            %{header: "Authorization", prefix: "Bearer ",
              actor_jwt: %{audiences: ["core.bree-dev.svc"], expiration_seconds: 600}}
          ]}
      }}

      %{tls_passthrough: %{hostnames: ["github.com"], ports: [22]}}

  `ports` is a list of port numbers or `:all`; leaving it out takes Substrate's
  default (80 for `http`, 443 for `https`; `tls_passthrough` requires it).
  `effects` is optional on `http` and `https`. Each replaced header sets
  `header`, optionally `prefix`, and exactly one of `credential_uri` or
  `actor_jwt`. Substrate validates the values; this module checks only the
  shape and rejects unknown keys.
  """

  alias Bree.Substrate.Error
  alias Substrate.Ateapi.V1, as: Api

  defstruct [:atespace, :actor, :uid, :version, rules: []]

  @type ports :: [pos_integer()] | :all
  @type header ::
          %{
            required(:header) => String.t(),
            optional(:prefix) => String.t(),
            optional(:credential_uri) => String.t(),
            optional(:actor_jwt) => %{
              audiences: [String.t()],
              expiration_seconds: pos_integer()
            }
          }
  @type http_rule :: %{
          required(:hostnames) => [String.t()],
          optional(:ports) => ports(),
          optional(:effects) => %{replace_headers: [header()]}
        }
  @type rule ::
          %{http: http_rule()}
          | %{https: http_rule()}
          | %{tls_passthrough: %{hostnames: [String.t()], ports: ports()}}

  @type t :: %__MODULE__{
          atespace: String.t(),
          actor: String.t(),
          uid: String.t(),
          version: integer(),
          rules: [rule()]
        }

  @doc "Translates rules to proto `EgressRule`s."
  @spec rules_to_proto([rule()]) :: {:ok, [Api.EgressRule.t()]} | {:error, Error.t()}
  def rules_to_proto(rules) when is_list(rules) do
    {:ok, Enum.map(rules, &rule_to_proto/1)}
  catch
    {:invalid_rule, message} -> {:error, Error.new(:invalid_argument, message)}
  end

  def rules_to_proto(other), do: {:error, invalid("rules must be a list, got: #{inspect(other)}")}

  @doc "Translates proto `EgressRule`s back to rule maps."
  @spec rules_from_proto([Api.EgressRule.t()]) :: [rule()]
  def rules_from_proto(rules), do: Enum.map(rules, &rule_from_proto/1)

  @doc false
  @spec from_proto(Api.EgressPolicy.t(), String.t()) :: t()
  def from_proto(%Api.EgressPolicy{} = policy, actor) do
    meta = policy.metadata || %Api.ResourceMetadata{}

    %__MODULE__{
      atespace: meta.atespace,
      actor: actor,
      uid: meta.uid,
      version: meta.version,
      rules: rules_from_proto(policy.rules)
    }
  end

  defp rule_to_proto(%{http: rule} = r) when map_size(r) == 1,
    do: %Api.EgressRule{http: struct(Api.HttpRule, http_fields(rule, "http"))}

  defp rule_to_proto(%{https: rule} = r) when map_size(r) == 1,
    do: %Api.EgressRule{https: struct(Api.HttpsRule, http_fields(rule, "https"))}

  defp rule_to_proto(%{tls_passthrough: rule} = r) when map_size(r) == 1 do
    keys!(rule, [:hostnames, :ports], "tls_passthrough")
    ports = Map.get(rule, :ports) || throw_invalid("tls_passthrough requires ports")

    %Api.EgressRule{
      tls_passthrough: %Api.TlsPassthroughRule{
        hostnames: hostnames!(rule),
        ports: ports_to_proto(ports)
      }
    }
  end

  defp rule_to_proto(other),
    do: throw_invalid("a rule has exactly one of http, https, tls_passthrough: #{inspect(other)}")

  defp http_fields(rule, kind) when is_map(rule) do
    keys!(rule, [:hostnames, :ports, :effects], kind)

    [
      hostnames: hostnames!(rule),
      ports: rule |> Map.get(:ports) |> ports_to_proto(),
      effects: rule |> Map.get(:effects) |> effects_to_proto()
    ]
  end

  defp http_fields(other, kind),
    do: throw_invalid("#{kind} rule must be a map: #{inspect(other)}")

  defp hostnames!(%{hostnames: [_ | _] = hostnames}) do
    if Enum.all?(hostnames, &is_binary/1),
      do: hostnames,
      else: throw_invalid("hostnames must be strings")
  end

  defp hostnames!(_), do: throw_invalid("a rule requires a non-empty list of hostnames")

  defp ports_to_proto(nil), do: nil
  defp ports_to_proto(:all), do: %Api.Ports{all: %Api.AllPorts{}}

  defp ports_to_proto([_ | _] = ports) do
    if Enum.all?(ports, &is_integer/1),
      do: %Api.Ports{numbers: ports},
      else: throw_invalid("ports must be integers or :all")
  end

  defp ports_to_proto(other), do: throw_invalid("invalid ports: #{inspect(other)}")

  defp effects_to_proto(nil), do: nil

  defp effects_to_proto(%{} = effects) do
    keys!(effects, [:replace_headers], "effects")

    %Api.HttpRuleEffects{
      replace_headers: effects |> Map.get(:replace_headers, []) |> Enum.map(&header_to_proto/1)
    }
  end

  defp effects_to_proto(other), do: throw_invalid("invalid effects: #{inspect(other)}")

  defp header_to_proto(%{header: header} = h) when is_binary(header) do
    keys!(h, [:header, :prefix, :credential_uri, :actor_jwt], "replace_headers")

    source =
      case h do
        %{credential_uri: uri, actor_jwt: _} when is_binary(uri) ->
          throw_invalid("#{header}: set one of credential_uri or actor_jwt, not both")

        %{credential_uri: uri} when is_binary(uri) ->
          [credential_uri: uri]

        %{actor_jwt: %{audiences: [_ | _] = aud, expiration_seconds: exp} = jwt}
        when is_integer(exp) and map_size(jwt) == 2 ->
          [actor_jwt: %Api.ActorJwtSource{audiences: aud, expiration_seconds: exp}]

        _ ->
          throw_invalid("#{header}: requires credential_uri or actor_jwt")
      end

    struct(Api.CredentialHeader, [header: header, prefix: Map.get(h, :prefix, "")] ++ source)
  end

  defp header_to_proto(other),
    do: throw_invalid("invalid replace_headers entry: #{inspect(other)}")

  defp keys!(map, allowed, where) do
    case Map.keys(map) -- allowed do
      [] -> :ok
      extra -> throw_invalid("unknown keys in #{where}: #{inspect(extra)}")
    end
  end

  defp rule_from_proto(%Api.EgressRule{http: %Api.HttpRule{} = r}),
    do: %{http: http_from_proto(r)}

  defp rule_from_proto(%Api.EgressRule{https: %Api.HttpsRule{} = r}),
    do: %{https: http_from_proto(r)}

  defp rule_from_proto(%Api.EgressRule{tls_passthrough: %Api.TlsPassthroughRule{} = r}),
    do: %{tls_passthrough: %{hostnames: r.hostnames, ports: ports_from_proto(r.ports)}}

  defp http_from_proto(rule) do
    %{hostnames: rule.hostnames}
    |> put_some(:ports, ports_from_proto(rule.ports))
    |> put_some(:effects, effects_from_proto(rule.effects))
  end

  defp ports_from_proto(nil), do: nil
  defp ports_from_proto(%Api.Ports{all: %Api.AllPorts{}}), do: :all
  defp ports_from_proto(%Api.Ports{numbers: numbers}), do: numbers

  defp effects_from_proto(nil), do: nil

  defp effects_from_proto(%Api.HttpRuleEffects{replace_headers: headers}),
    do: %{replace_headers: Enum.map(headers, &header_from_proto/1)}

  defp header_from_proto(%Api.CredentialHeader{} = h) do
    %{header: h.header}
    |> put_some(:prefix, if(h.prefix != "", do: h.prefix))
    |> put_some(:credential_uri, if(h.credential_uri != "", do: h.credential_uri))
    |> put_some(
      :actor_jwt,
      h.actor_jwt &&
        %{audiences: h.actor_jwt.audiences, expiration_seconds: h.actor_jwt.expiration_seconds}
    )
  end

  defp put_some(map, _key, nil), do: map
  defp put_some(map, key, value), do: Map.put(map, key, value)

  defp invalid(message), do: Error.new(:invalid_argument, message)

  defp throw_invalid(message), do: throw({:invalid_rule, message})
end
