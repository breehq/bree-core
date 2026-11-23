defmodule Bree.Substrate.EgressPolicyTest do
  use ExUnit.Case, async: true

  alias Bree.Substrate.{EgressPolicy, Error}
  alias Substrate.Ateapi.V1, as: Api

  @credential_rule %{
    https: %{
      hostnames: ["api.anthropic.com"],
      effects: %{
        replace_headers: [
          %{
            header: "x-api-key",
            credential_uri: "ate-secret://k8s.io/default/bree-dev-secrets/anthropic/api-key"
          },
          %{
            header: "Authorization",
            prefix: "Bearer ",
            credential_uri: "ate-secret://k8s.io/default/bree-dev-secrets/anthropic-oauth/token"
          }
        ]
      }
    }
  }

  @jwt_rule %{
    http: %{
      hostnames: ["core.bree-dev.svc"],
      ports: [4100],
      effects: %{
        replace_headers: [
          %{
            header: "Authorization",
            prefix: "Bearer ",
            actor_jwt: %{audiences: ["core.bree-dev.svc"], expiration_seconds: 600}
          }
        ]
      }
    }
  }

  test "translates an https rule with credential headers" do
    assert {:ok, [%Api.EgressRule{https: rule, http: nil}]} =
             EgressPolicy.rules_to_proto([@credential_rule])

    assert %Api.HttpsRule{hostnames: ["api.anthropic.com"], ports: nil} = rule

    assert [
             %Api.CredentialHeader{header: "x-api-key", prefix: "", actor_jwt: nil},
             %Api.CredentialHeader{header: "Authorization", prefix: "Bearer "}
           ] = rule.effects.replace_headers
  end

  test "translates an http rule with ports and an actor JWT" do
    assert {:ok, [%Api.EgressRule{http: rule}]} = EgressPolicy.rules_to_proto([@jwt_rule])
    assert rule.ports == %Api.Ports{numbers: [4100]}

    assert [
             %Api.CredentialHeader{
               credential_uri: "",
               actor_jwt: %Api.ActorJwtSource{
                 audiences: ["core.bree-dev.svc"],
                 expiration_seconds: 600
               }
             }
           ] = rule.effects.replace_headers
  end

  test "translates all ports and tls passthrough" do
    rules = [
      %{http: %{hostnames: ["example.com"], ports: :all}},
      %{tls_passthrough: %{hostnames: ["github.com"], ports: [22, 443]}}
    ]

    assert {:ok, [%Api.EgressRule{http: http}, %Api.EgressRule{tls_passthrough: tls}]} =
             EgressPolicy.rules_to_proto(rules)

    assert http.ports == %Api.Ports{all: %Api.AllPorts{}}
    assert tls.ports == %Api.Ports{numbers: [22, 443]}
  end

  test "round-trips through the proto" do
    rules = [
      @credential_rule,
      @jwt_rule,
      %{http: %{hostnames: ["a.example"], ports: :all}},
      %{tls_passthrough: %{hostnames: ["b.example"], ports: [22]}}
    ]

    {:ok, proto} = EgressPolicy.rules_to_proto(rules)
    encoded = Api.EgressPolicy.encode(%Api.EgressPolicy{rules: proto})
    assert EgressPolicy.rules_from_proto(Api.EgressPolicy.decode(encoded).rules) == rules
  end

  test "an empty list clears the rules" do
    assert {:ok, []} = EgressPolicy.rules_to_proto([])
  end

  for {label, rule} <- [
        {"no kind", %{hostnames: ["x"]}},
        {"two kinds", %{http: %{hostnames: ["x"]}, https: %{hostnames: ["x"]}}},
        {"no hostnames", %{https: %{hostnames: []}}},
        {"unknown key", %{https: %{hostnames: ["x"], replaceHeaders: []}}},
        {"bad ports", %{http: %{hostnames: ["x"], ports: ["80"]}}},
        {"passthrough without ports", %{tls_passthrough: %{hostnames: ["x"]}}},
        {"header without source",
         %{https: %{hostnames: ["x"], effects: %{replace_headers: [%{header: "a"}]}}}},
        {"header with both sources",
         %{
           https: %{
             hostnames: ["x"],
             effects: %{
               replace_headers: [
                 %{
                   header: "a",
                   credential_uri: "ate-secret://x/y/z",
                   actor_jwt: %{audiences: ["a"], expiration_seconds: 600}
                 }
               ]
             }
           }
         }}
      ] do
    test "rejects a rule with #{label}" do
      assert {:error, %Error{code: :invalid_argument, status: 3}} =
               EgressPolicy.rules_to_proto([unquote(Macro.escape(rule))])
    end
  end

  test "rejects rules that are not a list" do
    assert {:error, %Error{code: :invalid_argument}} = EgressPolicy.rules_to_proto(%{})
  end
end
