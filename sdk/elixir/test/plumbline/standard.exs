[
  %Plumbline.Standard.Requirement{
    id: "client.intent",
    boundary: "Ixway.Client.Intent.new/1",
    must: "Build a valid intent without relaxing a caller constraint.",
    cases: %{
      "headers" => "Preserve the capability, locality, latency, cost and required capabilities.",
      "dialect" => "Use the Claude-compatible spelling when requested.",
      "priority" => "Keep scheduling priority independent of the latency SLO.",
      "batch" => "Omit the SLO header for batch latency.",
      "invalid" => "Reject unsupported capabilities, residency and cost constraints.",
      "wire" => "Use the same header names as the cross-language contract.",
      "latency" => "Accept positive integer milliseconds, interactive and batch modes.",
      "price" => "Require a positive cost limit and preserve decimal strings.",
      "model" => "Require a supported prefix followed by a nonempty model name.",
      "options" => "Reject malformed options and identify unknown fields."
    }
  },
  %Plumbline.Standard.Requirement{
    id: "client.annotations",
    boundary: "Ixway.Client.Annotations.artifact_payload/1",
    must: "Validate annotation identity, bounds and values before delivery.",
    cases: %{
      "identity" => "Normalize trace and span identifiers and reject content uploads.",
      "strings" => "Enforce field limits in bytes without truncating values.",
      "outcomes" => "Bound encoded values and distinguish false and zero from absent fields.",
      "feedback" => "Preserve score precision and timezone offsets."
    }
  },
  %Plumbline.Standard.Requirement{
    id: "client.transport",
    boundary: "Ixway.Client.doctor/3",
    must: "Keep credentials scoped and preserve uncertain delivery outcomes.",
    cases: %{
      "discovery" => "Send the model key only to the catalogue and honor profile policy.",
      "invalid" => "Reject malformed instance and model contracts.",
      "unknown" => "Avoid automatic resubmission after a timeout.",
      "status" => "Retain HTTP rejection status even without an error envelope.",
      "credentials" => "Use endpoint-specific credentials and preserve pending receipt identity."
    }
  }
]
