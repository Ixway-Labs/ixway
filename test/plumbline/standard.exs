[
  %Plumbline.Standard.Requirement{
    id: "budget.admission",
    boundary: "Ixway.Gateway.Budget.enforce/2",
    must: "Compare recorded spend and the preflight estimate in integer micro-USD.",
    cases: %{
      "under" => "Accept estimates below the remaining budget.",
      "over" => "Preserve the estimate, spend and reset instant in the refusal.",
      "reached" => "Refuse new work at the limit even with a zero estimate.",
      "exact" => "Accept an exact fit and refuse the next micro-USD.",
      "unlimited" => "Allow an unlimited key regardless of the estimate."
    }
  },
  %Plumbline.Standard.Requirement{
    id: "billing.interval",
    boundary: "Ixway.Gateway.BillingPolicy.active?/2",
    must: "Apply an agreement only within its declared UTC interval.",
    cases: %{
      "renewal" => "Activate at the opening instant and expire at the closing instant.",
      "invalid" => "Reject missing, malformed and offset boundaries."
    }
  },
  %Plumbline.Standard.Requirement{
    id: "tenant.authority",
    boundary: "Ixway.SharedRuntime.Context.within/3",
    must: "Bind validated tenant authority to one process and restore its previous scope.",
    cases: %{
      "verified" => "Reject mismatched purposes, stale bindings and altered assignment evidence.",
      "nested" =>
        "Reject a conflicting tenant and unwind authority after errors, throws or exits.",
      "task" => "Require explicit re-entry in a spawned process.",
      "revisions" => "Check fence and actor revision boundaries even with a valid adapter proof."
    }
  },
  %Plumbline.Standard.Requirement{
    id: "routing.fallback",
    boundary: "Ixway.Gateway.Fallback.target/3",
    must: "Keep reserve activation within eligibility and spending authority.",
    cases: %{
      "billing" => "Preserve authorization for a single billed generation.",
      "filters" => "Recheck the candidate set and previous attempts for each trigger.",
      "reserved" => "Keep a shared reserve out of ranking and activate it at most once.",
      "invalid" => "Reject policies without a valid trigger, target or primary."
    }
  },
  %Plumbline.Standard.Requirement{
    id: "pricing.tiers",
    boundary: "Ixway.Pricing.TierRates.build/2",
    must: "Derive effective unit prices from the recorded meters alone.",
    cases: %{
      "absent" => "No lines yield no rates.",
      "decimal" => "Preserve decimal precision across meters.",
      "tariff" => "Prefer the recorded tariff for a single line.",
      "weighted" => "Weight repeated lines without depending on their order.",
      "unpriced" => "Keep a missing price unknown.",
      "compaction" => "Attribute message tiers only when cache totals agree.",
      "zero" => "Avoid division by zero.",
      "discount" => "Compute the observed cache read discount.",
      "volume" => "Calculate ratios using unit prices across unequal volumes.",
      "incomplete" => "Abstain when either price is unknown.",
      "partial" => "Keep missing tokens independent of a recorded charge."
    }
  },
  %Plumbline.Standard.Requirement{
    id: "quotes.limits",
    boundary: "Ixway.Economics.Quotes.cap/2",
    must: "Honor the caller's maximum charge and the request scope of a quote.",
    cases: %{
      "ceiling" => "Require a real bound that fits the caller's ceiling.",
      "decimal" => "Reject malformed and oversized cost limits.",
      "tokens" => "Account for all supported output token limits.",
      "scope" => "Keep credentials out of the quote fingerprint and bind routing headers."
    }
  },
  %Plumbline.Standard.Requirement{
    id: "extraction.closed_turn",
    boundary: "Ixway.Observe.Extract.Ephemeral.closed_turn/1",
    must: "Offer only the latest closed turn from an in-memory request.",
    cases: %{
      "responses" => "Read Responses input as a conversation.",
      "open" => "Keep an unclosed turn pending.",
      "close" => "Digest only the turn before the new boundary.",
      "latest" => "Offer the most recently closed turn once.",
      "tools" => "Keep tool results in the same turn.",
      "detectors" => "Derive detector candidates from the in-memory body.",
      "thinking" => "Keep thinking blocks out of memo identity.",
      "empty" => "Abstain on an empty conversation."
    }
  }
]
