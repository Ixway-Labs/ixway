# Local inference

ixway can run its own intelligence on hardware you control, and can place
client traffic on self-hosted engines using measured performance. This page
covers the three steps that need a format or a deployment recipe: running an
engine for ixway's features, calibrating a GPU deployment from measurements,
and importing model classes from an external evaluation system.

On this page:

- [Run ixway Intelligence on your hardware](#run-ixway-intelligence-on-your-hardware)
- [Calibrate a deployment](#calibrate-a-deployment)
- [External model performance contract](#external-model-performance-contract)

## Run ixway Intelligence on your hardware {: #run-ixway-intelligence-on-your-hardware}
<!-- doc: summary="Run a local model server for ixway's own features: where the engine runs, the address ixway uses, and Compose or Kubernetes GPU recipes." keys="" keywords="local engine ollama vllm gpu intelligence connection self-hosted same host network loopback compose kubernetes apple silicon metal" access="configure_intelligence" -->

A model server can run beside ixway or on another machine. In
**Settings › Intelligence › Connections**, choose where the engine runs and
supply the address the ixway process can reach. Use the model name the engine
serves. Start with one feature, such as labeling. Test the model, then review
the assignment and its data permissions. Client traffic can keep using a
different provider.

| Deployment | Where to run the engine | Address from ixway |
|---|---|---|
| Native host or VM | An independently supervised Ollama or vLLM process with access to the attached GPU | Loopback when both processes share the host network |
| Compose | An engine service on the gateway's private Compose network | The service's DNS name, such as `http://intelligence-engine:11434` |
| Kubernetes, same pod | An engine container with a GPU limit beside the gateway | `http://127.0.0.1:11434` |
| Another machine or pod | An authenticated engine or its TLS reverse proxy | An explicit LAN or service address reachable from the workers |

For a native host running Ollama, pull the model you selected and list the
models available at its API. On Apple Silicon, run Ollama natively for Metal
acceleration. Configure a loopback endpoint only for workers on that machine.
For vLLM, use the model's served name and its OpenAI-compatible endpoint.

Each address that shares a physical accelerator consumes the same capacity.
An HTTP response or a model list shows only that the engine is reachable. Use
a bounded feature test to check the output a feature needs, and a real
permitted workload to decide whether the model's quality and latency are
acceptable. The native fingerprint embedder has its own weights and placement
settings (see [local intelligence](intelligence.md#local-intelligence)).

### Compose with a dedicated NVIDIA GPU {: #compose-with-a-dedicated-nvidia-gpu}

Use the optional Compose overlay `deploy/compose.intelligence.yaml` beside the
normal deployment files. The host needs a GPU visible to Docker and the NVIDIA
Container Toolkit. Set `OLLAMA_IMAGE` to an approved Ollama image tag or
digest, and `MODEL` to a model that fits the available memory. From the
directory with the Compose files and the installation's environment:

```sh
docker compose -f compose.yaml -f compose.intelligence.yaml up -d intelligence-engine
docker compose -f compose.yaml -f compose.intelligence.yaml exec intelligence-engine ollama pull "$MODEL"
docker compose -f compose.yaml -f compose.intelligence.yaml exec intelligence-engine ollama list
```

The engine requests one GPU, loads one model, allows one concurrent generation
and stores weights in a named volume. The overlay publishes no host port, and
the default gateway does not depend on this service to start. Size the model
and context for the device, and leave CPU and memory headroom for the gateway.
For a different host, use its network endpoint. The vault requires HTTPS for
stored credentials sent beyond loopback. For an isolated service without
authentication, leave the credential empty. Ollama's container guide and
Docker's GPU support guide cover the engine and the device reservation.

### Kubernetes with an attached GPU {: #kubernetes-with-an-attached-gpu}

On a GPU-enabled node with the vendor device plugin installed, add the
following container to the gateway pod template. Replace the image reference
with the approved image and mount a model volume from that deployment. The
engine binds to loopback, which reaches both containers in the pod. Populate
the model cache before enabling any feature. Start with one gateway replica
and one GPU reservation while you qualify the deployment.

```yaml
- name: intelligence-engine
  image: ollama/ollama:YOUR_APPROVED_TAG
  env:
    - { name: OLLAMA_HOST, value: "127.0.0.1:11434" }
    - { name: OLLAMA_NO_CLOUD, value: "1" }
    - { name: OLLAMA_NUM_PARALLEL, value: "1" }
    - { name: OLLAMA_MAX_LOADED_MODELS, value: "1" }
  resources:
    limits:
      nvidia.com/gpu: 1
  volumeMounts:
    - { name: intelligence-models, mountPath: /root/.ollama }
```

For example, provision a persistent volume claim named `intelligence-models`
and add `{name: intelligence-models, persistentVolumeClaim: {claimName: intelligence-models}}`
under the pod's `volumes`. Run `kubectl exec POD -c intelligence-engine -- ollama list`
to inspect the deployed models. A pod with a GPU limit needs a schedulable GPU
for every active replica. With a single GPU and several gateway replicas, run
the engine as a separate workload behind a private Service that every
executing node can reach, and qualify that network path and its permissions.
An unavailable engine must leave ordinary gateway traffic able to run.

## Calibrate a deployment {: #calibrate-a-deployment}
<!-- doc: summary="Import engine measurements for a GPU deployment so placement can reorder replicas on measured prefill, decode and load rates." keys="" keywords="calibration measurements prefill decode load ttft gpu deployment replica placement strata samples freshness mix ixway.fleet.calibrate template" access="configure_gateway" -->

On **Gateway › Providers & Models**, open **Import measurements or quality
proposals**, then **Calibrate a GPU deployment**. Select an explicitly
inventoried model and prepare an import template after declaring its artifact
revision, quantization, context, resource group, replica group and deployment
revision. The template binds those facts, the serving endpoint, the engine,
the workload scope and the declared parallelism. Filling the template,
reviewing it and saving it are separate steps; none runs inference or changes
placement mode.

Collect completed measurements from the engine with actual input and output
token counts. `prefill_ms` and `decode_ms` must describe those same counts and
exclude queue time and weight-loading time. Client time to first token
combines phases and transport, so it cannot establish prefill throughput.
Cached prompts and estimated tokens cannot establish uncached phase rates.
Keep prompts, output bodies and credentials out of the measurement document.

The version-1 structure is below. Its one illustrative sample deliberately has
incomplete coverage: replace the identity with a freshly prepared template and
supply real measurement dates and samples. The example does not qualify a
deployment or recommend throughput values.

```json
{
  "schema_version": 1,
  "source_ref": "operator-corpus-2026-10-01",
  "identity": {
    "backend_id": "workstation",
    "model": "qwen-model",
    "engine": "ollama",
    "base_url": "http://workstation.lan:11434",
    "resource_group": "workstation-gpu",
    "replica_group": "qwen-pool",
    "deployment_revision": "deploy-1",
    "artifact_revision": "reviewed-weights-digest",
    "quantization": "Q4_K_M",
    "context_tokens": 8192,
    "workload_scope": "gateway_only",
    "max_parallel": 1
  },
  "samples": [
    {
      "id": "measurement-001",
      "observed_at": "2026-10-01T12:00:00Z",
      "input_tokens": 128,
      "output_tokens": 32,
      "prefill_ms": 400,
      "decode_ms": 800,
      "load_ms": 6000,
      "concurrency": 1,
      "state": "cold",
      "cache_state": "uncached",
      "token_source": "engine",
      "timing_source": "engine"
    }
  ]
}
```

An import accepts at most **2,048 samples and 1 MiB**, with unique sample IDs
and UTC timestamps. `token_source` is `engine` or `provider_usage`,
`timing_source` is `engine`, and `cache_state` is `uncached`. Durations are
positive, except `load_ms`, which may be zero and is required for cold
samples. Input and output counts are positive, and their sum must fit the
declared context. The schema refuses unknown fields and future observations.

The estimator summarizes 16 strata and uses the minimum of each represented
stratum's lower-quartile prefill and decode rates. Cold load uses its 90th
percentile. These are conservative estimates, not confidence bounds.

| Axis | Buckets |
|---|---|
| Input | Short: ≤2,048 tokens; long: >2,048 |
| Output | Short: ≤256 tokens; long: >256 |
| Concurrency | Serial: 1; concurrent: >1 |
| Weights | Cold; warm |

Imported calibration supports analytic reordering only with **at least 50
samples and at least three in every stratum**. An incomplete import can be
saved for inspection, but keeps the prior replica order. These fixed buckets
cannot give complete coverage for small-context models or for resources that
can only run serial work. Keep a disclosed manual performance declaration for
those deployments; do not invent samples or exceed a safe resource limit to
satisfy coverage.

Calibration stays fresh for seven days from the **oldest included sample**, so
adding a recent sample does not refresh an old corpus. Expired, invalid or
drifted calibration declines analytic reordering. Changing the endpoint, the
deployment or artifact identity, quantization, context, resource or replica
identity, scope, parallelism or the numeric rates can invalidate imported
evidence. Save rechecks the reviewed state against the locked topology, and
concurrent edits need another review. The Models editor can explicitly **use
manual declarations and remove imported calibration evidence**, which returns
rates to their declared basis rather than treating them as measured.

Saved profiles keep aggregate rates, the source reference, coverage, the
sample count, first and last dates, expiry, deployment and profile
fingerprints, and a canonical sample digest. Raw samples are not kept in the
topology. Keep the original corpus yourself if reproducibility matters: the
digest identifies it without proving its measurements are truthful.

For offline validation and proposal generation, from a source checkout:

```sh
mix ixway.fleet.calibrate --input measurements.json
mix ixway.fleet.calibrate --input measurements.json --out proposal.json
```

The task loads configuration without starting ixway, calling providers or
writing settings. An output file must not already exist. `--max-age-days`
accepts 1 to 30 for the offline proposal and defaults to seven; the import
review always uses seven days. A stale corpus keeps its original dates. The
import takes the original measurement document and recomputes its proposal;
the generated proposal is for inspection, not a replacement input. The task
compiles the checkout it runs from, so do not run it in a checkout a running
server was built from.

## External model performance contract {: #external-model-performance-contract}
<!-- doc: summary="The version-1 manifest an external evaluation system supplies to propose Light, Standard and Frontier classes for existing models." keys="" keywords="external model performance manifest clustering tier light standard frontier quality class confidence axes targets evidence import" access="configure_gateway" -->

**Review external model performance**, under **Import measurements or quality
proposals** on **Gateway › Providers & Models**, accepts a
provider-independent version-1 JSON manifest from your performance-clustering
system. The manifest carries evidence; ixway runs no clustering algorithm and
needs no proprietary sidecar. A manifest proposes Light, Standard and Frontier
classes for existing model declarations, independently of GPU calibration.

```json
{
  "schema_version": 1,
  "generation": "cluster-generation-12",
  "source_ref": "reviewed-evaluation-corpus-12",
  "evaluated_at": "2026-10-01T12:00:00Z",
  "expires_at": "2026-10-08T12:00:00Z",
  "models": [
    {
      "id": "qwen-model",
      "revision": "reviewed-weights-digest",
      "tier": "standard",
      "confidence": 0.9,
      "axes": [
        {"name": "task_success", "value": 0.8, "unit": "fraction", "confidence": 0.9}
      ],
      "targets": [{"backend": "workstation", "model": "qwen-model"}]
    }
  ]
}
```

This example is illustrative evidence, not a claim about any model's quality.
An import accepts at most 1 MiB, 256 models, 32 distinct named axes per model
and 16 exact target bindings per model, with **at most 256 approved target
bindings in the whole manifest**. External `{id, revision}` pairs and
backend and model bindings must each be unique across the manifest. Schema
fields are exact: unknown fields, duplicate identities or bindings, invalid
confidence, future evaluation dates, expired imports and known artifact
revision mismatches are refused. Confidence is in `[0, 1]`, axis values are
bounded numbers, and units are stated explicitly. A missing deployment
artifact revision stays unverified and needs a person to review the identity.

Review the affected class changes and their provenance before you save. Save
rechecks the current inventory, the evidence's freshness and the affected
deployment and model state. It updates existing operator quality
declarations, keeps capabilities and the backend's model inventory, and keeps
bounded `performance_evidence` provenance. It does not add approved bindings
to routing profiles, change modes or infer entitlements. The key, class and
capability, residency, budget and lifecycle constraints still decide whether
a target is eligible.

The manifest's expiry blocks a stale **import**. It does not remove a class
declaration an operator saved earlier, or change active routes, when the
evidence expires. Review declarations again when their supporting evidence or
intended tasks change. The external system supplies quality input; placement
chooses hardware beneath that approved pool.
