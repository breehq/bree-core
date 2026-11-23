defmodule Substrate.Ateapi.V1.SnapshotOwner do
  @moduledoc false

  use Protobuf,
    enum: true,
    full_name: "substrate.ateapi.v1.SnapshotOwner",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :SNAPSHOT_OWNER_UNSPECIFIED, 0
  field :SNAPSHOT_OWNER_ACTOR, 1
  field :SNAPSHOT_OWNER_TAG, 2
end

defmodule Substrate.Ateapi.V1.SnapshotStorageState do
  @moduledoc false

  use Protobuf,
    enum: true,
    full_name: "substrate.ateapi.v1.SnapshotStorageState",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :SNAPSHOT_STORAGE_STATE_UNSPECIFIED, 0
  field :SNAPSHOT_STORAGE_STATE_PENDING, 1
  field :SNAPSHOT_STORAGE_STATE_COMPLETED, 2
end

defmodule Substrate.Ateapi.V1.SnapshotFidelity do
  @moduledoc false

  use Protobuf,
    enum: true,
    full_name: "substrate.ateapi.v1.SnapshotFidelity",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :SNAPSHOT_FIDELITY_UNSPECIFIED, 0
  field :SNAPSHOT_FIDELITY_VOLUMES, 1
  field :SNAPSHOT_FIDELITY_ROOTFS, 2
  field :SNAPSHOT_FIDELITY_MEMORY, 3
end

defmodule Substrate.Ateapi.V1.TagScope do
  @moduledoc false

  use Protobuf,
    enum: true,
    full_name: "substrate.ateapi.v1.TagScope",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :TAG_SCOPE_UNSPECIFIED, 0
  field :TAG_SCOPE_ATESPACE, 1
  field :TAG_SCOPE_PUBLISHED, 2
end

defmodule Substrate.Ateapi.V1.ActorState do
  @moduledoc false

  use Protobuf,
    enum: true,
    full_name: "substrate.ateapi.v1.ActorState",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :ACTOR_STATE_UNSPECIFIED, 0
  field :ACTOR_STATE_RESUMING, 1
  field :ACTOR_STATE_RUNNING, 2
  field :ACTOR_STATE_SUSPENDING, 3
  field :ACTOR_STATE_SUSPENDED, 4
  field :ACTOR_STATE_CRASHED, 5
  field :ACTOR_STATE_DELETING, 6
  field :ACTOR_STATE_REVERTING, 7
end

defmodule Substrate.Ateapi.V1.GoldenSnapshotMode do
  @moduledoc false

  use Protobuf,
    enum: true,
    full_name: "substrate.ateapi.v1.GoldenSnapshotMode",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :GOLDEN_SNAPSHOT_MODE_UNSPECIFIED, 0
  field :GOLDEN_SNAPSHOT_MODE_ENABLED, 1
  field :GOLDEN_SNAPSHOT_MODE_DISABLED, 2
end

defmodule Substrate.Ateapi.V1.ActorMetadataField do
  @moduledoc false

  use Protobuf,
    enum: true,
    full_name: "substrate.ateapi.v1.ActorMetadataField",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :ACTOR_METADATA_FIELD_UNSPECIFIED, 0
  field :ACTOR_METADATA_FIELD_NAME, 1
  field :ACTOR_METADATA_FIELD_ATESPACE, 2
  field :ACTOR_METADATA_FIELD_UID, 3
end

defmodule Substrate.Ateapi.V1.DurabilityMode do
  @moduledoc false

  use Protobuf,
    enum: true,
    full_name: "substrate.ateapi.v1.DurabilityMode",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :DURABILITY_MODE_UNSPECIFIED, 0
  field :DURABILITY_MODE_SYNCHRONOUS, 1
  field :DURABILITY_MODE_ASYNCHRONOUS, 2
end

defmodule Substrate.Ateapi.V1.WorkerState do
  @moduledoc false

  use Protobuf,
    enum: true,
    full_name: "substrate.ateapi.v1.WorkerState",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :WORKER_STATE_UNSPECIFIED, 0
  field :WORKER_STATE_ACTIVE, 1
  field :WORKER_STATE_DRAINING, 2
  field :WORKER_STATE_UNAVAILABLE, 3
end

defmodule Substrate.Ateapi.V1.Scope do
  @moduledoc false

  use Protobuf,
    enum: true,
    full_name: "substrate.ateapi.v1.Scope",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :SCOPE_UNSPECIFIED, 0
  field :SCOPE_ATESPACE, 1
  field :SCOPE_GLOBAL, 2
end

defmodule Substrate.Ateapi.V1.ObjectSnapshot do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.ObjectSnapshot",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :snapshot_uri, 1, type: :string, json_name: "snapshotUri"
end

defmodule Substrate.Ateapi.V1.SnapshotStorage do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.SnapshotStorage",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :state, 1, type: Substrate.Ateapi.V1.SnapshotStorageState, enum: true
  field :object, 2, type: Substrate.Ateapi.V1.ObjectSnapshot
end

defmodule Substrate.Ateapi.V1.Snapshot do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.Snapshot",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :uuid, 1, type: :string
  field :generation, 2, type: :int32
  field :owner, 3, type: Substrate.Ateapi.V1.SnapshotOwner, enum: true
  field :fidelity, 4, type: Substrate.Ateapi.V1.SnapshotFidelity, enum: true
  field :actor_template_uid, 5, type: :string, json_name: "actorTemplateUid"
  field :locality, 6, type: :string

  field :durable_snapshot, 7,
    type: Substrate.Ateapi.V1.SnapshotStorage,
    json_name: "durableSnapshot"

  field :sandbox_runtime, 8,
    type: Substrate.Ateapi.V1.ActorSandboxRuntime,
    json_name: "sandboxRuntime"
end

defmodule Substrate.Ateapi.V1.Selector.MatchLabelsEntry do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.Selector.MatchLabelsEntry",
    map: true,
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :key, 1, type: :string
  field :value, 2, type: :string
end

defmodule Substrate.Ateapi.V1.Selector do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.Selector",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :match_labels, 1,
    repeated: true,
    type: Substrate.Ateapi.V1.Selector.MatchLabelsEntry,
    json_name: "matchLabels",
    map: true
end

defmodule Substrate.Ateapi.V1.ResourceMetadata do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.ResourceMetadata",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :atespace, 1, type: :string
  field :name, 2, type: :string
  field :uid, 3, type: :string
  field :version, 4, type: :int64
  field :create_time, 5, type: Google.Protobuf.Timestamp, json_name: "createTime"
  field :update_time, 6, type: Google.Protobuf.Timestamp, json_name: "updateTime"
  field :delete_time, 7, type: Google.Protobuf.Timestamp, json_name: "deleteTime"
end

defmodule Substrate.Ateapi.V1.ExternalVolumes do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.ExternalVolumes",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :volumes, 1, repeated: true, type: Substrate.Ateapi.V1.ExternalVolumeStatus
end

defmodule Substrate.Ateapi.V1.ExternalVolumeStatus.VolumeContextEntry do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.ExternalVolumeStatus.VolumeContextEntry",
    map: true,
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :key, 1, type: :string
  field :value, 2, type: :string
end

defmodule Substrate.Ateapi.V1.ExternalVolumeStatus do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.ExternalVolumeStatus",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :name, 1, type: :string
  field :storage_volume_id, 2, type: :string, json_name: "storageVolumeId"
  field :volume_type, 3, type: :string, json_name: "volumeType"

  field :volume_context, 4,
    repeated: true,
    type: Substrate.Ateapi.V1.ExternalVolumeStatus.VolumeContextEntry,
    json_name: "volumeContext",
    map: true
end

defmodule Substrate.Ateapi.V1.Actor do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.Actor",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :metadata, 1, type: Substrate.Ateapi.V1.ResourceMetadata
  field :actor_template, 2, type: Substrate.Ateapi.V1.ObjectRef, json_name: "actorTemplate"
  field :worker_selector, 3, type: Substrate.Ateapi.V1.Selector, json_name: "workerSelector"
  field :source_tag, 4, type: Substrate.Ateapi.V1.ObjectRef, json_name: "sourceTag"
  field :status, 5, type: Substrate.Ateapi.V1.ActorStatus
end

defmodule Substrate.Ateapi.V1.EgressPolicy do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.EgressPolicy",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :metadata, 1, type: Substrate.Ateapi.V1.ResourceMetadata
  field :rules, 2, repeated: true, type: Substrate.Ateapi.V1.EgressRule
end

defmodule Substrate.Ateapi.V1.EgressPolicyTemplate do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.EgressPolicyTemplate",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :rules, 1, repeated: true, type: Substrate.Ateapi.V1.EgressRule
end

defmodule Substrate.Ateapi.V1.EgressRule do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.EgressRule",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :http, 1, type: Substrate.Ateapi.V1.HttpRule
  field :https, 2, type: Substrate.Ateapi.V1.HttpsRule

  field :tls_passthrough, 3,
    type: Substrate.Ateapi.V1.TlsPassthroughRule,
    json_name: "tlsPassthrough"
end

defmodule Substrate.Ateapi.V1.HttpRule do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.HttpRule",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :hostnames, 1, repeated: true, type: :string
  field :ports, 2, type: Substrate.Ateapi.V1.Ports
  field :effects, 3, type: Substrate.Ateapi.V1.HttpRuleEffects
end

defmodule Substrate.Ateapi.V1.HttpsRule do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.HttpsRule",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :hostnames, 1, repeated: true, type: :string
  field :ports, 2, type: Substrate.Ateapi.V1.Ports
  field :effects, 3, type: Substrate.Ateapi.V1.HttpRuleEffects
end

defmodule Substrate.Ateapi.V1.TlsPassthroughRule do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.TlsPassthroughRule",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :hostnames, 1, repeated: true, type: :string
  field :ports, 2, type: Substrate.Ateapi.V1.Ports
end

defmodule Substrate.Ateapi.V1.Ports do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.Ports",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :all, 1, type: Substrate.Ateapi.V1.AllPorts
  field :numbers, 2, repeated: true, type: :int32
end

defmodule Substrate.Ateapi.V1.AllPorts do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.AllPorts",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3
end

defmodule Substrate.Ateapi.V1.HttpRuleEffects do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.HttpRuleEffects",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :replace_headers, 1,
    repeated: true,
    type: Substrate.Ateapi.V1.CredentialHeader,
    json_name: "replaceHeaders"
end

defmodule Substrate.Ateapi.V1.CredentialHeader do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.CredentialHeader",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :header, 1, type: :string
  field :prefix, 2, type: :string
  field :credential_uri, 3, type: :string, json_name: "credentialUri"
  field :actor_jwt, 4, type: Substrate.Ateapi.V1.ActorJwtSource, json_name: "actorJwt"
end

defmodule Substrate.Ateapi.V1.ActorJwtSource do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.ActorJwtSource",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :audiences, 1, repeated: true, type: :string
  field :expiration_seconds, 2, type: :int64, json_name: "expirationSeconds"
end

defmodule Substrate.Ateapi.V1.ActorStatus do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.ActorStatus",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :state, 1, type: Substrate.Ateapi.V1.ActorState, enum: true

  field :worker_assignment, 2,
    type: Substrate.Ateapi.V1.WorkerAssignment,
    json_name: "workerAssignment"

  field :external_volumes, 3,
    type: Substrate.Ateapi.V1.ExternalVolumes,
    json_name: "externalVolumes"

  field :crash, 4, type: Substrate.Ateapi.V1.ActorCrash
  field :assigned_node, 5, type: :string, json_name: "assignedNode"
  field :snapshots, 6, repeated: true, type: Substrate.Ateapi.V1.Snapshot
  field :last_assigned_generation, 7, type: :int32, json_name: "lastAssignedGeneration"
end

defmodule Substrate.Ateapi.V1.ActorCrash do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.ActorCrash",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :message, 1, type: :string
  field :crash_time, 2, type: Google.Protobuf.Timestamp, json_name: "crashTime"
end

defmodule Substrate.Ateapi.V1.WorkerAssignment do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.WorkerAssignment",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :worker, 6, type: Substrate.Ateapi.V1.ObjectRef
  field :worker_namespace, 1, type: :string, json_name: "workerNamespace"
  field :worker_pool, 2, type: :string, json_name: "workerPool"
  field :worker_pod, 3, type: :string, json_name: "workerPod"
  field :worker_pod_uid, 4, type: :string, json_name: "workerPodUid"
  field :worker_pod_ips, 5, repeated: true, type: :string, json_name: "workerPodIps"
  field :node_name, 7, type: :string, json_name: "nodeName"
  field :worker_epoch, 8, type: :int64, json_name: "workerEpoch"

  field :sandbox_runtime, 9,
    type: Substrate.Ateapi.V1.ActorSandboxRuntime,
    json_name: "sandboxRuntime"

  field :worker_spiffe_id, 10, type: :string, json_name: "workerSpiffeId"
end

defmodule Substrate.Ateapi.V1.TagStatus do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.TagStatus",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :snapshot, 1, type: Substrate.Ateapi.V1.Snapshot
  field :actor_template_uid, 2, type: :string, json_name: "actorTemplateUid"
end

defmodule Substrate.Ateapi.V1.Tag do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.Tag",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :metadata, 1, type: Substrate.Ateapi.V1.ResourceMetadata
  field :status, 2, type: Substrate.Ateapi.V1.TagStatus
  field :scope, 3, type: Substrate.Ateapi.V1.TagScope, enum: true
  field :source_actor, 4, type: Substrate.Ateapi.V1.ObjectRef, json_name: "sourceActor"
end

defmodule Substrate.Ateapi.V1.Atespace do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.Atespace",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :metadata, 1, type: Substrate.Ateapi.V1.ResourceMetadata
end

defmodule Substrate.Ateapi.V1.ObjectRef do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.ObjectRef",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :atespace, 1, type: :string
  field :name, 2, type: :string
end

defmodule Substrate.Ateapi.V1.ActorTemplate do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.ActorTemplate",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :metadata, 1, type: Substrate.Ateapi.V1.ResourceMetadata
  field :worker_selector, 2, type: Substrate.Ateapi.V1.Selector, json_name: "workerSelector"
  field :containers, 3, repeated: true, type: Substrate.Ateapi.V1.Container
  field :volumes, 4, repeated: true, type: Substrate.Ateapi.V1.Volume
  field :snapshot_config, 5, type: Substrate.Ateapi.V1.SnapshotConfig, json_name: "snapshotConfig"
  field :resources, 6, type: Substrate.Ateapi.V1.ResourceRequirements

  field :golden_egress_policy, 9,
    type: Substrate.Ateapi.V1.EgressPolicyTemplate,
    json_name: "goldenEgressPolicy"

  field :status, 7, type: Substrate.Ateapi.V1.ActorTemplateStatus
end

defmodule Substrate.Ateapi.V1.ResourceRequirements do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.ResourceRequirements",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :limits, 1, type: Substrate.Ateapi.V1.Resources
end

defmodule Substrate.Ateapi.V1.Resources do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.Resources",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :cpu_millicores, 1, type: :int64, json_name: "cpuMillicores"
  field :memory_bytes, 2, type: :int64, json_name: "memoryBytes"
end

defmodule Substrate.Ateapi.V1.GoldenSnapshotStatus do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.GoldenSnapshotStatus",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :golden_tag, 1, type: Substrate.Ateapi.V1.ObjectRef, json_name: "goldenTag"
  field :snapshot_time, 2, type: Google.Protobuf.Timestamp, json_name: "snapshotTime"
  field :error_message, 3, type: :string, json_name: "errorMessage"
end

defmodule Substrate.Ateapi.V1.ActorTemplateStatus do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.ActorTemplateStatus",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :golden_snapshot_status, 1,
    type: Substrate.Ateapi.V1.GoldenSnapshotStatus,
    json_name: "goldenSnapshotStatus"
end

defmodule Substrate.Ateapi.V1.SnapshotConfig do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.SnapshotConfig",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :storage_location, 1, type: :string, json_name: "storageLocation"

  field :preferred_fidelity, 2,
    type: Substrate.Ateapi.V1.SnapshotFidelity,
    json_name: "preferredFidelity",
    enum: true

  field :golden_snapshot_config, 3,
    type: Substrate.Ateapi.V1.GoldenSnapshotConfig,
    json_name: "goldenSnapshotConfig"
end

defmodule Substrate.Ateapi.V1.GoldenSnapshotConfig do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.GoldenSnapshotConfig",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :mode, 1, type: Substrate.Ateapi.V1.GoldenSnapshotMode, enum: true
end

defmodule Substrate.Ateapi.V1.Container do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.Container",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :name, 1, type: :string
  field :image, 2, type: :string
  field :command, 3, repeated: true, type: :string
  field :args, 4, repeated: true, type: :string
  field :env, 5, repeated: true, type: Substrate.Ateapi.V1.EnvVar
  field :wakeup_probe, 6, type: Substrate.Ateapi.V1.WakeupProbe, json_name: "wakeupProbe"

  field :volume_mounts, 7,
    repeated: true,
    type: Substrate.Ateapi.V1.VolumeMount,
    json_name: "volumeMounts"

  field :security_context, 8,
    type: Substrate.Ateapi.V1.SecurityContext,
    json_name: "securityContext"

  field :resources, 9, type: Substrate.Ateapi.V1.ResourceRequirements
end

defmodule Substrate.Ateapi.V1.SecurityContext do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.SecurityContext",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :capabilities, 1, type: Substrate.Ateapi.V1.Capabilities
end

defmodule Substrate.Ateapi.V1.Capabilities do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.Capabilities",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :add, 1, repeated: true, type: :string
  field :drop, 2, repeated: true, type: :string
end

defmodule Substrate.Ateapi.V1.EnvVar do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.EnvVar",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :name, 1, type: :string
  field :value, 2, type: :string, deprecated: false
end

defmodule Substrate.Ateapi.V1.WakeupProbe do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.WakeupProbe",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :http_get, 1, type: Substrate.Ateapi.V1.HttpGetAction, json_name: "httpGet"
  field :timeout_seconds, 2, type: :int32, json_name: "timeoutSeconds"
end

defmodule Substrate.Ateapi.V1.HttpGetAction do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.HttpGetAction",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :path, 1, type: :string
  field :port, 2, type: :int32
end

defmodule Substrate.Ateapi.V1.Volume do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.Volume",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :name, 1, type: :string
  field :durable_dir, 2, type: Substrate.Ateapi.V1.DurableDirVolumeSource, json_name: "durableDir"
  field :external, 3, type: Substrate.Ateapi.V1.ExternalVolumeSource
  field :system_info, 4, type: Substrate.Ateapi.V1.SystemInfoVolumeSource, json_name: "systemInfo"
  field :image, 5, type: Substrate.Ateapi.V1.ImageVolumeSource
end

defmodule Substrate.Ateapi.V1.ExternalVolumeSource do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.ExternalVolumeSource",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :template, 1, type: Substrate.Ateapi.V1.ExternalVolumeTemplate
end

defmodule Substrate.Ateapi.V1.ImageVolumeSource do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.ImageVolumeSource",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :reference, 1, type: :string
end

defmodule Substrate.Ateapi.V1.DurableDirVolumeSource do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.DurableDirVolumeSource",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3
end

defmodule Substrate.Ateapi.V1.ExternalVolumeTemplate do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.ExternalVolumeTemplate",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :capacity_bytes, 1, type: :int64, json_name: "capacityBytes"
  field :storage_class_name, 2, type: :string, json_name: "storageClassName"
end

defmodule Substrate.Ateapi.V1.SystemInfoVolumeSource do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.SystemInfoVolumeSource",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :data_sources, 1,
    repeated: true,
    type: Substrate.Ateapi.V1.SystemInfoDataSource,
    json_name: "dataSources"
end

defmodule Substrate.Ateapi.V1.SystemInfoDataSource do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.SystemInfoDataSource",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :actor_metadata, 1,
    type: Substrate.Ateapi.V1.ActorMetadataDataSource,
    json_name: "actorMetadata"

  field :trust_bundle, 2,
    type: Substrate.Ateapi.V1.TrustBundleDataSource,
    json_name: "trustBundle"
end

defmodule Substrate.Ateapi.V1.ActorMetadataDataSource do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.ActorMetadataDataSource",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :items, 1, repeated: true, type: Substrate.Ateapi.V1.ActorMetadataItem
end

defmodule Substrate.Ateapi.V1.ActorMetadataItem do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.ActorMetadataItem",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :field, 1, type: Substrate.Ateapi.V1.ActorMetadataField, enum: true
  field :path, 2, type: :string
end

defmodule Substrate.Ateapi.V1.TrustBundleDataSource do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.TrustBundleDataSource",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :names, 1, repeated: true, type: :string
  field :path, 2, type: :string
end

defmodule Substrate.Ateapi.V1.VolumeMount do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.VolumeMount",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :name, 1, type: :string
  field :mount_path, 2, type: :string, json_name: "mountPath"
end

defmodule Substrate.Ateapi.V1.CreateAtespaceRequest do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.CreateAtespaceRequest",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :atespace, 1, type: Substrate.Ateapi.V1.Atespace
end

defmodule Substrate.Ateapi.V1.GetAtespaceRequest do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.GetAtespaceRequest",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :atespace, 1, type: Substrate.Ateapi.V1.ObjectRef
end

defmodule Substrate.Ateapi.V1.ListAtespacesRequest do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.ListAtespacesRequest",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :options, 1, type: Substrate.Ateapi.V1.ListOptions
end

defmodule Substrate.Ateapi.V1.ListAtespacesResponse do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.ListAtespacesResponse",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :atespaces, 1, repeated: true, type: Substrate.Ateapi.V1.Atespace
  field :next_page_token, 2, type: :string, json_name: "nextPageToken"
end

defmodule Substrate.Ateapi.V1.DeleteAtespaceRequest do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.DeleteAtespaceRequest",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :atespace, 1, type: Substrate.Ateapi.V1.ObjectRef
  field :options, 2, type: Substrate.Ateapi.V1.DeleteOptions
end

defmodule Substrate.Ateapi.V1.CreateActorTemplateRequest do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.CreateActorTemplateRequest",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :actor_template, 1, type: Substrate.Ateapi.V1.ActorTemplate, json_name: "actorTemplate"
end

defmodule Substrate.Ateapi.V1.GetActorTemplateRequest do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.GetActorTemplateRequest",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :actor_template, 1, type: Substrate.Ateapi.V1.ObjectRef, json_name: "actorTemplate"
end

defmodule Substrate.Ateapi.V1.ListActorTemplatesRequest do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.ListActorTemplatesRequest",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :atespace, 1, type: :string
  field :options, 2, type: Substrate.Ateapi.V1.ListOptions
end

defmodule Substrate.Ateapi.V1.ListActorTemplatesResponse do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.ListActorTemplatesResponse",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :actor_templates, 1,
    repeated: true,
    type: Substrate.Ateapi.V1.ActorTemplate,
    json_name: "actorTemplates"

  field :next_page_token, 2, type: :string, json_name: "nextPageToken"
end

defmodule Substrate.Ateapi.V1.DeleteActorTemplateRequest do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.DeleteActorTemplateRequest",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :actor_template, 1, type: Substrate.Ateapi.V1.ObjectRef, json_name: "actorTemplate"
  field :options, 2, type: Substrate.Ateapi.V1.DeleteOptions
end

defmodule Substrate.Ateapi.V1.GetActorRequest do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.GetActorRequest",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :actor, 1, type: Substrate.Ateapi.V1.ObjectRef
end

defmodule Substrate.Ateapi.V1.CreateActorRequest do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.CreateActorRequest",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :actor, 1, type: Substrate.Ateapi.V1.Actor
end

defmodule Substrate.Ateapi.V1.UpdateActorRequest do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.UpdateActorRequest",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :actor, 1, type: Substrate.Ateapi.V1.Actor
end

defmodule Substrate.Ateapi.V1.SuspendActorRequest do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.SuspendActorRequest",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :actor, 1, type: Substrate.Ateapi.V1.ObjectRef
  field :options, 2, type: Substrate.Ateapi.V1.SuspendOptions
end

defmodule Substrate.Ateapi.V1.SuspendActorResponse do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.SuspendActorResponse",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :actor, 1, type: Substrate.Ateapi.V1.Actor
end

defmodule Substrate.Ateapi.V1.SuspendOptions do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.SuspendOptions",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :mode, 1, type: Substrate.Ateapi.V1.DurabilityMode, enum: true
end

defmodule Substrate.Ateapi.V1.ResumeActorRequest do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.ResumeActorRequest",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :actor, 1, type: Substrate.Ateapi.V1.ObjectRef
end

defmodule Substrate.Ateapi.V1.ResumeActorResponse do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.ResumeActorResponse",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :actor, 1, type: Substrate.Ateapi.V1.Actor
  field :resumed, 2, type: :bool
end

defmodule Substrate.Ateapi.V1.RevertActorRequest do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.RevertActorRequest",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :actor, 1, type: Substrate.Ateapi.V1.ObjectRef
end

defmodule Substrate.Ateapi.V1.RevertActorResponse do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.RevertActorResponse",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :actor, 1, type: Substrate.Ateapi.V1.Actor
end

defmodule Substrate.Ateapi.V1.DeleteActorRequest do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.DeleteActorRequest",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :actor, 1, type: Substrate.Ateapi.V1.ObjectRef
  field :options, 2, type: Substrate.Ateapi.V1.DeleteOptions
end

defmodule Substrate.Ateapi.V1.GetActorEgressPolicyRequest do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.GetActorEgressPolicyRequest",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :actor, 1, type: Substrate.Ateapi.V1.ObjectRef
  field :name, 2, type: :string
end

defmodule Substrate.Ateapi.V1.CreateActorEgressPolicyRequest do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.CreateActorEgressPolicyRequest",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :actor, 1, type: Substrate.Ateapi.V1.ObjectRef
  field :egress_policy, 2, type: Substrate.Ateapi.V1.EgressPolicy, json_name: "egressPolicy"
end

defmodule Substrate.Ateapi.V1.UpdateActorEgressPolicyRequest do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.UpdateActorEgressPolicyRequest",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :actor, 1, type: Substrate.Ateapi.V1.ObjectRef
  field :egress_policy, 2, type: Substrate.Ateapi.V1.EgressPolicy, json_name: "egressPolicy"
end

defmodule Substrate.Ateapi.V1.DeleteActorEgressPolicyRequest do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.DeleteActorEgressPolicyRequest",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :actor, 1, type: Substrate.Ateapi.V1.ObjectRef
  field :name, 2, type: :string
  field :options, 3, type: Substrate.Ateapi.V1.DeleteOptions
end

defmodule Substrate.Ateapi.V1.GetTagRequest do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.GetTagRequest",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :tag, 1, type: Substrate.Ateapi.V1.ObjectRef
end

defmodule Substrate.Ateapi.V1.MintActorJwtRequest do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.MintActorJwtRequest",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :actor, 1, type: Substrate.Ateapi.V1.ObjectRef
  field :audiences, 2, repeated: true, type: :string
  field :expiration_seconds, 3, type: :int64, json_name: "expirationSeconds"
end

defmodule Substrate.Ateapi.V1.MintActorJwtResponse do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.MintActorJwtResponse",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :actor_jwt, 1, type: :string, json_name: "actorJwt", deprecated: false
  field :expire_time, 2, type: Google.Protobuf.Timestamp, json_name: "expireTime"
end

defmodule Substrate.Ateapi.V1.ListTagsRequest do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.ListTagsRequest",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :atespace, 1, type: :string
  field :options, 2, type: Substrate.Ateapi.V1.ListOptions
end

defmodule Substrate.Ateapi.V1.ListTagsResponse do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.ListTagsResponse",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :tags, 1, repeated: true, type: Substrate.Ateapi.V1.Tag
  field :next_page_token, 2, type: :string, json_name: "nextPageToken"
end

defmodule Substrate.Ateapi.V1.CreateTagRequest do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.CreateTagRequest",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :tag, 1, type: Substrate.Ateapi.V1.Tag
end

defmodule Substrate.Ateapi.V1.UpdateTagRequest do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.UpdateTagRequest",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :tag, 1, type: Substrate.Ateapi.V1.Tag
end

defmodule Substrate.Ateapi.V1.DeleteTagRequest do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.DeleteTagRequest",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :tag, 1, type: Substrate.Ateapi.V1.ObjectRef
  field :options, 2, type: Substrate.Ateapi.V1.DeleteOptions
end

defmodule Substrate.Ateapi.V1.DeleteOptions do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.DeleteOptions",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :version, 1, type: :int64
  field :uid, 2, type: :string
end

defmodule Substrate.Ateapi.V1.ListOptions do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.ListOptions",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :page_size, 1, type: :int32, json_name: "pageSize"
  field :page_token, 2, type: :string, json_name: "pageToken"
end

defmodule Substrate.Ateapi.V1.ListWorkerActorAssignmentsRequest do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.ListWorkerActorAssignmentsRequest",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :worker, 1, type: Substrate.Ateapi.V1.ObjectRef
  field :options, 2, type: Substrate.Ateapi.V1.ListOptions
end

defmodule Substrate.Ateapi.V1.ListWorkerActorAssignmentsResponse do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.ListWorkerActorAssignmentsResponse",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :actor_assignments, 1,
    repeated: true,
    type: Substrate.Ateapi.V1.ActorAssignment,
    json_name: "actorAssignments"

  field :next_page_token, 2, type: :string, json_name: "nextPageToken"
end

defmodule Substrate.Ateapi.V1.ListWorkersRequest do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.ListWorkersRequest",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :options, 1, type: Substrate.Ateapi.V1.ListOptions
end

defmodule Substrate.Ateapi.V1.ListWorkersResponse do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.ListWorkersResponse",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :workers, 1, repeated: true, type: Substrate.Ateapi.V1.Worker
  field :next_page_token, 2, type: :string, json_name: "nextPageToken"
end

defmodule Substrate.Ateapi.V1.GetWorkerRequest do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.GetWorkerRequest",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :worker, 1, type: Substrate.Ateapi.V1.ObjectRef
end

defmodule Substrate.Ateapi.V1.CreateWorkerRequest do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.CreateWorkerRequest",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :worker, 1, type: Substrate.Ateapi.V1.Worker
end

defmodule Substrate.Ateapi.V1.UpdateWorkerRequest do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.UpdateWorkerRequest",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :worker, 1, type: Substrate.Ateapi.V1.Worker
end

defmodule Substrate.Ateapi.V1.DeleteWorkerRequest do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.DeleteWorkerRequest",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :worker, 1, type: Substrate.Ateapi.V1.ObjectRef
  field :options, 2, type: Substrate.Ateapi.V1.DeleteOptions
end

defmodule Substrate.Ateapi.V1.DrainWorkerRequest do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.DrainWorkerRequest",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :worker, 1, type: Substrate.Ateapi.V1.ObjectRef
end

defmodule Substrate.Ateapi.V1.DrainWorkerResponse do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.DrainWorkerResponse",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :worker, 1, type: Substrate.Ateapi.V1.Worker
end

defmodule Substrate.Ateapi.V1.MarkWorkerAvailableRequest do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.MarkWorkerAvailableRequest",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :worker, 1, type: Substrate.Ateapi.V1.ObjectRef
end

defmodule Substrate.Ateapi.V1.MarkWorkerAvailableResponse do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.MarkWorkerAvailableResponse",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :worker, 1, type: Substrate.Ateapi.V1.Worker
end

defmodule Substrate.Ateapi.V1.MarkWorkerUnavailableRequest do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.MarkWorkerUnavailableRequest",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :worker, 1, type: Substrate.Ateapi.V1.ObjectRef
end

defmodule Substrate.Ateapi.V1.MarkWorkerUnavailableResponse do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.MarkWorkerUnavailableResponse",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :worker, 1, type: Substrate.Ateapi.V1.Worker
end

defmodule Substrate.Ateapi.V1.ListActorsRequest do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.ListActorsRequest",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :atespace, 1, type: :string
  field :options, 2, type: Substrate.Ateapi.V1.ListOptions
end

defmodule Substrate.Ateapi.V1.ListActorsResponse do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.ListActorsResponse",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :actors, 1, repeated: true, type: Substrate.Ateapi.V1.Actor
  field :next_page_token, 2, type: :string, json_name: "nextPageToken"
end

defmodule Substrate.Ateapi.V1.Worker.LabelsEntry do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.Worker.LabelsEntry",
    map: true,
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :key, 1, type: :string
  field :value, 2, type: :string
end

defmodule Substrate.Ateapi.V1.Worker do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.Worker",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :metadata, 1, type: Substrate.Ateapi.V1.ResourceMetadata
  field :worker_namespace, 2, type: :string, json_name: "workerNamespace"
  field :worker_pool, 3, type: :string, json_name: "workerPool"
  field :worker_pod, 4, type: :string, json_name: "workerPod"
  field :worker_pod_uid, 5, type: :string, json_name: "workerPodUid"
  field :node_name, 6, type: :string, json_name: "nodeName"
  field :worker_spiffe_id, 7, type: :string, json_name: "workerSpiffeId"
  field :labels, 8, repeated: true, type: Substrate.Ateapi.V1.Worker.LabelsEntry, map: true
  field :status, 9, type: Substrate.Ateapi.V1.WorkerStatus
end

defmodule Substrate.Ateapi.V1.WorkerStatus do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.WorkerStatus",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :state, 1, type: Substrate.Ateapi.V1.WorkerState, enum: true
  field :capacity, 2, type: Substrate.Ateapi.V1.WorkerResources
  field :allocated, 3, type: Substrate.Ateapi.V1.WorkerResources
  field :observed_epoch, 4, type: :int64, json_name: "observedEpoch"

  field :sandbox_classes, 5,
    repeated: true,
    type: Substrate.Ateapi.V1.WorkerSandboxClass,
    json_name: "sandboxClasses"

  field :ips, 6, repeated: true, type: :string
  field :issued_epoch, 7, type: :int64, json_name: "issuedEpoch"
  field :registered_epoch, 8, type: :int64, json_name: "registeredEpoch"
end

defmodule Substrate.Ateapi.V1.WorkerSandboxClass do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.WorkerSandboxClass",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :sandbox_class, 1, type: :string, json_name: "sandboxClass"

  field :default_runtime, 2,
    type: Substrate.Ateapi.V1.WorkerSandboxRuntime,
    json_name: "defaultRuntime"

  field :restorable_runtimes, 3,
    repeated: true,
    type: Substrate.Ateapi.V1.WorkerSandboxRuntime,
    json_name: "restorableRuntimes"
end

defmodule Substrate.Ateapi.V1.WorkerSandboxRuntime do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.WorkerSandboxRuntime",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :version, 1, type: Substrate.Ateapi.V1.VersionedSandboxCompat
  field :actor_overhead, 2, type: Substrate.Ateapi.V1.RuntimeOverhead, json_name: "actorOverhead"
end

defmodule Substrate.Ateapi.V1.RuntimeOverhead do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.RuntimeOverhead",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :memory_bytes, 1, type: :int64, json_name: "memoryBytes"
  field :memory_bytes_per_gib, 2, type: :int64, json_name: "memoryBytesPerGib"
end

defmodule Substrate.Ateapi.V1.ActorSandboxRuntime do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.ActorSandboxRuntime",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :sandbox_class, 1, type: :string, json_name: "sandboxClass"
  field :version, 2, type: Substrate.Ateapi.V1.VersionedSandboxCompat
end

defmodule Substrate.Ateapi.V1.VersionedSandboxCompat do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.VersionedSandboxCompat",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :schema_version, 1, type: :string, json_name: "schemaVersion"
  field :attributes, 2, repeated: true, type: Substrate.Ateapi.V1.AttributeEntry
end

defmodule Substrate.Ateapi.V1.AttributeEntry do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.AttributeEntry",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :key, 1, type: :string
  field :value, 2, type: :string
end

defmodule Substrate.Ateapi.V1.WorkerResources do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.WorkerResources",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :cpu_millicores, 1, type: :int64, json_name: "cpuMillicores"
  field :memory_bytes, 2, type: :int64, json_name: "memoryBytes"
  field :actors, 3, type: :int32
end

defmodule Substrate.Ateapi.V1.ActorAssignment do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.ActorAssignment",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :metadata, 1, type: Substrate.Ateapi.V1.ResourceMetadata
  field :actor, 2, type: Substrate.Ateapi.V1.ObjectRef
  field :actor_uid, 3, type: :string, json_name: "actorUid"
  field :resources, 4, type: Substrate.Ateapi.V1.Resources
end

defmodule Substrate.Ateapi.V1.AcquireWorkerEpochRequest do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.AcquireWorkerEpochRequest",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :worker, 1, type: Substrate.Ateapi.V1.ObjectRef
end

defmodule Substrate.Ateapi.V1.AcquireWorkerEpochResponse do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.AcquireWorkerEpochResponse",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :epoch, 1, type: :int64
end

defmodule Substrate.Ateapi.V1.RegisterWorkerRequest do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.RegisterWorkerRequest",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :worker, 1, type: Substrate.Ateapi.V1.ObjectRef
  field :epoch, 3, type: :int64
  field :ips, 4, repeated: true, type: :string
  field :capacity, 2, type: Substrate.Ateapi.V1.WorkerResources
end

defmodule Substrate.Ateapi.V1.RegisterWorkerResponse do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.RegisterWorkerResponse",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :worker, 1, type: Substrate.Ateapi.V1.Worker
end

defmodule Substrate.Ateapi.V1.SetWorkerSandboxRuntimesRequest do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.SetWorkerSandboxRuntimesRequest",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :worker, 1, type: Substrate.Ateapi.V1.ObjectRef
  field :epoch, 2, type: :int64

  field :sandbox_classes, 3,
    repeated: true,
    type: Substrate.Ateapi.V1.WorkerSandboxClass,
    json_name: "sandboxClasses"
end

defmodule Substrate.Ateapi.V1.SetWorkerSandboxRuntimesResponse do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.SetWorkerSandboxRuntimesResponse",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :worker, 1, type: Substrate.Ateapi.V1.Worker
end

defmodule Substrate.Ateapi.V1.MintWorkerActorCertificateRequest do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.MintWorkerActorCertificateRequest",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :actor, 1, type: Substrate.Ateapi.V1.ObjectRef
  field :actor_uid, 2, type: :string, json_name: "actorUid"
  field :certificate_signing_request, 3, type: :bytes, json_name: "certificateSigningRequest"
  field :worker, 4, type: Substrate.Ateapi.V1.ObjectRef
end

defmodule Substrate.Ateapi.V1.MintWorkerActorCertificateResponse do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.MintWorkerActorCertificateResponse",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :actor_certificates, 1, repeated: true, type: :bytes, json_name: "actorCertificates"
end

defmodule Substrate.Ateapi.V1.MintWorkerActorJwtRequest do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.MintWorkerActorJwtRequest",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :actor, 1, type: Substrate.Ateapi.V1.ObjectRef
  field :actor_uid, 2, type: :string, json_name: "actorUid"
  field :audiences, 3, repeated: true, type: :string
end

defmodule Substrate.Ateapi.V1.MintWorkerActorJwtResponse do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.MintWorkerActorJwtResponse",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :actor_jwt, 1, type: :string, json_name: "actorJwt", deprecated: false
  field :expire_time, 2, type: Google.Protobuf.Timestamp, json_name: "expireTime"
end

defmodule Substrate.Ateapi.V1.RequestActorSuspendRequest do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.RequestActorSuspendRequest",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :worker, 1, type: Substrate.Ateapi.V1.ObjectRef
  field :actor, 2, type: Substrate.Ateapi.V1.ObjectRef
  field :actor_uid, 3, type: :string, json_name: "actorUid"
end

defmodule Substrate.Ateapi.V1.RequestActorSuspendResponse do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.RequestActorSuspendResponse",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :actor, 1, type: Substrate.Ateapi.V1.Actor
end

defmodule Substrate.Ateapi.V1.ReportActorCrashedRequest do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.ReportActorCrashedRequest",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :worker, 1, type: Substrate.Ateapi.V1.ObjectRef
  field :actor, 2, type: Substrate.Ateapi.V1.ObjectRef
  field :actor_uid, 3, type: :string, json_name: "actorUid"
  field :message, 4, type: :string
end

defmodule Substrate.Ateapi.V1.ReportActorCrashedResponse do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.ReportActorCrashedResponse",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :actor, 1, type: Substrate.Ateapi.V1.Actor
end

defmodule Substrate.Ateapi.V1.ReportActorSnapshotStateRequest do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.ReportActorSnapshotStateRequest",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :actor, 1, type: Substrate.Ateapi.V1.ObjectRef
  field :actor_uid, 2, type: :string, json_name: "actorUid"
  field :state, 3, type: Substrate.Ateapi.V1.ActorSnapshotState
end

defmodule Substrate.Ateapi.V1.ReportActorSnapshotStateResponse do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.ReportActorSnapshotStateResponse",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3
end

defmodule Substrate.Ateapi.V1.ActorSnapshotState do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.ActorSnapshotState",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :latest_local, 1, type: Substrate.Ateapi.V1.SnapshotReport, json_name: "latestLocal"
  field :uploading, 2, type: Substrate.Ateapi.V1.SnapshotReport
  field :latest_durable, 3, type: Substrate.Ateapi.V1.SnapshotReport, json_name: "latestDurable"
  field :upload_due_time, 4, type: Google.Protobuf.Timestamp, json_name: "uploadDueTime"
end

defmodule Substrate.Ateapi.V1.SnapshotReport do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.SnapshotReport",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :uuid, 1, type: :string
  field :generation, 2, type: :int32
  field :fidelity, 3, type: Substrate.Ateapi.V1.SnapshotFidelity, enum: true
  field :object, 4, type: Substrate.Ateapi.V1.ObjectSnapshot
  field :local_commit_time, 5, type: Google.Protobuf.Timestamp, json_name: "localCommitTime"

  field :durable_complete_time, 6,
    type: Google.Protobuf.Timestamp,
    json_name: "durableCompleteTime"
end

defmodule Substrate.Ateapi.V1.AccessPolicy do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.AccessPolicy",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :metadata, 1, type: Substrate.Ateapi.V1.ResourceMetadata
  field :bindings, 2, repeated: true, type: Substrate.Ateapi.V1.Binding
end

defmodule Substrate.Ateapi.V1.Binding do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.Binding",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :role, 1, type: :string
  field :members, 2, repeated: true, type: :string
end

defmodule Substrate.Ateapi.V1.GetGlobalAccessPolicyRequest do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.GetGlobalAccessPolicyRequest",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :name, 1, type: :string
end

defmodule Substrate.Ateapi.V1.CreateGlobalAccessPolicyRequest do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.CreateGlobalAccessPolicyRequest",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :access_policy, 1, type: Substrate.Ateapi.V1.AccessPolicy, json_name: "accessPolicy"
end

defmodule Substrate.Ateapi.V1.UpdateGlobalAccessPolicyRequest do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.UpdateGlobalAccessPolicyRequest",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :access_policy, 1, type: Substrate.Ateapi.V1.AccessPolicy, json_name: "accessPolicy"
end

defmodule Substrate.Ateapi.V1.GetAtespaceAccessPolicyRequest do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.GetAtespaceAccessPolicyRequest",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :atespace, 1, type: Substrate.Ateapi.V1.ObjectRef
  field :name, 2, type: :string
end

defmodule Substrate.Ateapi.V1.CreateAtespaceAccessPolicyRequest do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.CreateAtespaceAccessPolicyRequest",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :atespace, 1, type: Substrate.Ateapi.V1.ObjectRef
  field :access_policy, 2, type: Substrate.Ateapi.V1.AccessPolicy, json_name: "accessPolicy"
end

defmodule Substrate.Ateapi.V1.UpdateAtespaceAccessPolicyRequest do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.UpdateAtespaceAccessPolicyRequest",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :atespace, 1, type: Substrate.Ateapi.V1.ObjectRef
  field :access_policy, 2, type: Substrate.Ateapi.V1.AccessPolicy, json_name: "accessPolicy"
end

defmodule Substrate.Ateapi.V1.DeleteAtespaceAccessPolicyRequest do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.DeleteAtespaceAccessPolicyRequest",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :atespace, 1, type: Substrate.Ateapi.V1.ObjectRef
  field :name, 2, type: :string
  field :options, 3, type: Substrate.Ateapi.V1.DeleteOptions
end

defmodule Substrate.Ateapi.V1.ResourceAnnotation do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.ResourceAnnotation",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :parents, 1, repeated: true, type: :string
  field :singleton, 2, type: :bool
  field :scope, 3, type: Substrate.Ateapi.V1.Scope, enum: true
  field :plural, 4, type: :string
end

defmodule Substrate.Ateapi.V1.MethodAnnotation do
  @moduledoc false

  use Protobuf,
    full_name: "substrate.ateapi.v1.MethodAnnotation",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :resource, 1, type: :string
end

defmodule Substrate.Ateapi.V1.Control.Service do
  @moduledoc false

  use GRPC.Service, name: "substrate.ateapi.v1.Control", protoc_gen_elixir_version: "0.17.1"

  rpc(:GetActor, Substrate.Ateapi.V1.GetActorRequest, Substrate.Ateapi.V1.Actor)

  rpc(:CreateActor, Substrate.Ateapi.V1.CreateActorRequest, Substrate.Ateapi.V1.Actor)

  rpc(:UpdateActor, Substrate.Ateapi.V1.UpdateActorRequest, Substrate.Ateapi.V1.Actor)

  rpc(
    :SuspendActor,
    Substrate.Ateapi.V1.SuspendActorRequest,
    Substrate.Ateapi.V1.SuspendActorResponse
  )

  rpc(
    :ResumeActor,
    Substrate.Ateapi.V1.ResumeActorRequest,
    Substrate.Ateapi.V1.ResumeActorResponse
  )

  rpc(
    :RevertActor,
    Substrate.Ateapi.V1.RevertActorRequest,
    Substrate.Ateapi.V1.RevertActorResponse
  )

  rpc(:DeleteActor, Substrate.Ateapi.V1.DeleteActorRequest, Substrate.Ateapi.V1.Actor)

  rpc(
    :GetActorEgressPolicy,
    Substrate.Ateapi.V1.GetActorEgressPolicyRequest,
    Substrate.Ateapi.V1.EgressPolicy
  )

  rpc(
    :CreateActorEgressPolicy,
    Substrate.Ateapi.V1.CreateActorEgressPolicyRequest,
    Substrate.Ateapi.V1.EgressPolicy
  )

  rpc(
    :UpdateActorEgressPolicy,
    Substrate.Ateapi.V1.UpdateActorEgressPolicyRequest,
    Substrate.Ateapi.V1.EgressPolicy
  )

  rpc(
    :DeleteActorEgressPolicy,
    Substrate.Ateapi.V1.DeleteActorEgressPolicyRequest,
    Substrate.Ateapi.V1.EgressPolicy
  )

  rpc(
    :MintActorJwt,
    Substrate.Ateapi.V1.MintActorJwtRequest,
    Substrate.Ateapi.V1.MintActorJwtResponse
  )

  rpc(:CreateTag, Substrate.Ateapi.V1.CreateTagRequest, Substrate.Ateapi.V1.Tag)

  rpc(:GetTag, Substrate.Ateapi.V1.GetTagRequest, Substrate.Ateapi.V1.Tag)

  rpc(:ListTags, Substrate.Ateapi.V1.ListTagsRequest, Substrate.Ateapi.V1.ListTagsResponse)

  rpc(:UpdateTag, Substrate.Ateapi.V1.UpdateTagRequest, Substrate.Ateapi.V1.Tag)

  rpc(:DeleteTag, Substrate.Ateapi.V1.DeleteTagRequest, Substrate.Ateapi.V1.Tag)

  rpc(
    :ListWorkers,
    Substrate.Ateapi.V1.ListWorkersRequest,
    Substrate.Ateapi.V1.ListWorkersResponse
  )

  rpc(:GetWorker, Substrate.Ateapi.V1.GetWorkerRequest, Substrate.Ateapi.V1.Worker)

  rpc(:CreateWorker, Substrate.Ateapi.V1.CreateWorkerRequest, Substrate.Ateapi.V1.Worker)

  rpc(:UpdateWorker, Substrate.Ateapi.V1.UpdateWorkerRequest, Substrate.Ateapi.V1.Worker)

  rpc(:DeleteWorker, Substrate.Ateapi.V1.DeleteWorkerRequest, Substrate.Ateapi.V1.Worker)

  rpc(
    :DrainWorker,
    Substrate.Ateapi.V1.DrainWorkerRequest,
    Substrate.Ateapi.V1.DrainWorkerResponse
  )

  rpc(
    :MarkWorkerAvailable,
    Substrate.Ateapi.V1.MarkWorkerAvailableRequest,
    Substrate.Ateapi.V1.MarkWorkerAvailableResponse
  )

  rpc(
    :MarkWorkerUnavailable,
    Substrate.Ateapi.V1.MarkWorkerUnavailableRequest,
    Substrate.Ateapi.V1.MarkWorkerUnavailableResponse
  )

  rpc(
    :ListWorkerActorAssignments,
    Substrate.Ateapi.V1.ListWorkerActorAssignmentsRequest,
    Substrate.Ateapi.V1.ListWorkerActorAssignmentsResponse
  )

  rpc(:ListActors, Substrate.Ateapi.V1.ListActorsRequest, Substrate.Ateapi.V1.ListActorsResponse)

  rpc(:CreateAtespace, Substrate.Ateapi.V1.CreateAtespaceRequest, Substrate.Ateapi.V1.Atespace)

  rpc(:GetAtespace, Substrate.Ateapi.V1.GetAtespaceRequest, Substrate.Ateapi.V1.Atespace)

  rpc(
    :ListAtespaces,
    Substrate.Ateapi.V1.ListAtespacesRequest,
    Substrate.Ateapi.V1.ListAtespacesResponse
  )

  rpc(:DeleteAtespace, Substrate.Ateapi.V1.DeleteAtespaceRequest, Substrate.Ateapi.V1.Atespace)

  rpc(
    :CreateActorTemplate,
    Substrate.Ateapi.V1.CreateActorTemplateRequest,
    Substrate.Ateapi.V1.ActorTemplate
  )

  rpc(
    :GetActorTemplate,
    Substrate.Ateapi.V1.GetActorTemplateRequest,
    Substrate.Ateapi.V1.ActorTemplate
  )

  rpc(
    :ListActorTemplates,
    Substrate.Ateapi.V1.ListActorTemplatesRequest,
    Substrate.Ateapi.V1.ListActorTemplatesResponse
  )

  rpc(
    :DeleteActorTemplate,
    Substrate.Ateapi.V1.DeleteActorTemplateRequest,
    Substrate.Ateapi.V1.ActorTemplate
  )

  rpc(
    :GetGlobalAccessPolicy,
    Substrate.Ateapi.V1.GetGlobalAccessPolicyRequest,
    Substrate.Ateapi.V1.AccessPolicy
  )

  rpc(
    :CreateGlobalAccessPolicy,
    Substrate.Ateapi.V1.CreateGlobalAccessPolicyRequest,
    Substrate.Ateapi.V1.AccessPolicy
  )

  rpc(
    :UpdateGlobalAccessPolicy,
    Substrate.Ateapi.V1.UpdateGlobalAccessPolicyRequest,
    Substrate.Ateapi.V1.AccessPolicy
  )

  rpc(
    :GetAtespaceAccessPolicy,
    Substrate.Ateapi.V1.GetAtespaceAccessPolicyRequest,
    Substrate.Ateapi.V1.AccessPolicy
  )

  rpc(
    :CreateAtespaceAccessPolicy,
    Substrate.Ateapi.V1.CreateAtespaceAccessPolicyRequest,
    Substrate.Ateapi.V1.AccessPolicy
  )

  rpc(
    :UpdateAtespaceAccessPolicy,
    Substrate.Ateapi.V1.UpdateAtespaceAccessPolicyRequest,
    Substrate.Ateapi.V1.AccessPolicy
  )

  rpc(
    :DeleteAtespaceAccessPolicy,
    Substrate.Ateapi.V1.DeleteAtespaceAccessPolicyRequest,
    Substrate.Ateapi.V1.AccessPolicy
  )
end

defmodule Substrate.Ateapi.V1.Control.Stub do
  @moduledoc false

  use GRPC.Stub, service: Substrate.Ateapi.V1.Control.Service
end

defmodule Substrate.Ateapi.V1.WorkerService.Service do
  @moduledoc false

  use GRPC.Service, name: "substrate.ateapi.v1.WorkerService", protoc_gen_elixir_version: "0.17.1"

  rpc(
    :AcquireWorkerEpoch,
    Substrate.Ateapi.V1.AcquireWorkerEpochRequest,
    Substrate.Ateapi.V1.AcquireWorkerEpochResponse
  )

  rpc(
    :RegisterWorker,
    Substrate.Ateapi.V1.RegisterWorkerRequest,
    Substrate.Ateapi.V1.RegisterWorkerResponse
  )

  rpc(
    :SetWorkerSandboxRuntimes,
    Substrate.Ateapi.V1.SetWorkerSandboxRuntimesRequest,
    Substrate.Ateapi.V1.SetWorkerSandboxRuntimesResponse
  )

  rpc(
    :MintWorkerActorCertificate,
    Substrate.Ateapi.V1.MintWorkerActorCertificateRequest,
    Substrate.Ateapi.V1.MintWorkerActorCertificateResponse
  )

  rpc(
    :MintWorkerActorJwt,
    Substrate.Ateapi.V1.MintWorkerActorJwtRequest,
    Substrate.Ateapi.V1.MintWorkerActorJwtResponse
  )

  rpc(
    :RequestActorSuspend,
    Substrate.Ateapi.V1.RequestActorSuspendRequest,
    Substrate.Ateapi.V1.RequestActorSuspendResponse
  )

  rpc(
    :ReportActorSnapshotState,
    Substrate.Ateapi.V1.ReportActorSnapshotStateRequest,
    Substrate.Ateapi.V1.ReportActorSnapshotStateResponse
  )

  rpc(
    :ReportActorCrashed,
    Substrate.Ateapi.V1.ReportActorCrashedRequest,
    Substrate.Ateapi.V1.ReportActorCrashedResponse
  )
end

defmodule Substrate.Ateapi.V1.WorkerService.Stub do
  @moduledoc false

  use GRPC.Stub, service: Substrate.Ateapi.V1.WorkerService.Service
end
