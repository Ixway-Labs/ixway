import { context, propagation, Span, SpanKind, trace } from "@opentelemetry/api";

const tracer = trace.getTracer("ixway.observe");
const kinds = new Set(["workflow", "agent", "model", "tool", "retrieval", "guardrail", "approval", "custom"]);

export async function withIxwaySpan<T>(
  kind: string,
  name: string,
  attributes: Record<string, string | number | boolean>,
  run: (span: Span) => Promise<T>,
): Promise<T> {
  if (!kinds.has(kind)) throw new Error(`unsupported ixway span kind: ${kind}`);

  return tracer.startActiveSpan(name, { kind: SpanKind.INTERNAL, attributes: { "ixway.span.kind": kind, ...attributes } }, async (span) => {
    try {
      return await run(span);
    } catch (error) {
      span.recordException(error as Error);
      throw error;
    } finally {
      span.end();
    }
  });
}

export function modelHeaders(
  application: string,
  assertions: Partial<Record<"environment" | "release" | "workflow" | "workflowVersion" | "conversationId", string>> = {},
): Record<string, string> {
  const headers: Record<string, string> = { "x-ixway-application": application };
  const mapping = {
    environment: "x-ixway-environment",
    release: "x-ixway-release",
    workflow: "x-ixway-workflow",
    workflowVersion: "x-ixway-workflow-version",
    conversationId: "x-ixway-conversation-id",
  } as const;

  for (const [key, header] of Object.entries(mapping)) {
    const value = assertions[key as keyof typeof assertions];
    if (value) headers[header] = value;
  }
  propagation.inject(context.active(), headers);
  return headers;
}

export function recordGatewayResponse(span: Span, headers: Headers | Record<string, string>): void {
  const requestId = headers instanceof Headers ? headers.get("x-ixway-request-id") : headers["x-ixway-request-id"];
  if (requestId) span.setAttribute("ixway.request.id", requestId);
}

type Annotation = { path: "outcomes" | "feedback" | "artifacts"; payload: Record<string, unknown> };

export function currentTraceId(): string {
  const traceId = trace.getSpan(context.active())?.spanContext().traceId;
  if (!traceId || /^0+$/.test(traceId)) throw new Error("an active recording span is required");
  return traceId;
}

export class AnnotationClient {
  private pending: Annotation[] = [];
  private tail: Promise<void> = Promise.resolve();

  constructor(
    private readonly endpoint: string,
    private readonly credential: string,
    private readonly batchSize = 20,
  ) {}

  recordOutcome(args: {
    name: string;
    value: boolean | number | string | Record<string, unknown> | unknown[];
    idempotencyKey: string;
    eligible: boolean;
    sourceKind: string;
    rubricName: string;
    rubricVersion: string;
    traceId?: string;
    unit?: string;
    evidenceRef?: string;
  }): void {
    this.enqueue("outcomes", compact({
      trace_id: args.traceId ?? currentTraceId(),
      name: args.name,
      value: args.value,
      idempotency_key: args.idempotencyKey,
      eligible: args.eligible,
      source_kind: args.sourceKind,
      rubric_name: args.rubricName,
      rubric_version: args.rubricVersion,
      unit: args.unit,
      evidence_ref: args.evidenceRef,
    }));
  }

  recordFeedback(args: {
    name: string;
    idempotencyKey: string;
    sourceKind: string;
    traceId?: string;
    spanId?: string;
    score?: number | string;
    label?: string;
    comment?: string;
    rubricVersion?: string;
  }): void {
    this.enqueue("feedback", compact({
      trace_id: args.traceId ?? currentTraceId(),
      span_id: args.spanId,
      name: args.name,
      idempotency_key: args.idempotencyKey,
      source_kind: args.sourceKind,
      score: args.score,
      label: args.label,
      comment: args.comment,
      rubric_version: args.rubricVersion,
    }));
  }

  recordArtifact(args: {
    name: string;
    kind: string;
    idempotencyKey: string;
    traceId?: string;
    spanId?: string;
    uri?: string;
    contentSha256?: string;
    metadata?: Record<string, unknown>;
  }): void {
    this.enqueue("artifacts", compact({
      trace_id: args.traceId ?? currentTraceId(),
      span_id: args.spanId,
      name: args.name,
      kind: args.kind,
      idempotency_key: args.idempotencyKey,
      uri: args.uri,
      content_sha256: args.contentSha256,
      metadata: args.metadata ?? {},
    }));
  }

  async flush(): Promise<void> {
    this.schedule();
    await this.tail;
  }

  private enqueue(path: Annotation["path"], payload: Record<string, unknown>): void {
    this.pending.push({ path, payload });
    if (this.pending.length >= this.batchSize) this.schedule();
  }

  private schedule(): void {
    if (this.pending.length === 0) return;
    const batch = this.pending.splice(0);
    this.tail = this.tail.then(() => this.send(batch));
  }

  private async send(batch: Annotation[]): Promise<void> {
    for (const item of batch) {
      const response = await fetch(`${this.endpoint.replace(/\/$/, "")}/api/telemetry/${item.path}`, {
        method: "POST",
        headers: { authorization: `Bearer ${this.credential}`, "content-type": "application/json" },
        body: JSON.stringify(item.payload),
      });
      if (!response.ok) throw new Error(`ixway annotation returned HTTP ${response.status}`);
    }
  }
}

function compact(value: Record<string, unknown>): Record<string, unknown> {
  return Object.fromEntries(Object.entries(value).filter(([, item]) => item !== undefined));
}
