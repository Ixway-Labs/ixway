import { addTraceProcessor, TracingProcessor } from "@openai/agents";

type NativeTrace = Parameters<TracingProcessor["onTraceStart"]>[0];
type NativeSpan = Parameters<TracingProcessor["onSpanStart"]>[0];
type Json = Record<string, unknown>;

export interface IxwayAgentsOptions {
  endpoint: string;
  credential: string;
  serviceName: string;
  serviceVersion?: string;
  environment?: string;
  includeContent?: boolean;
}

const contentKeys = new Set([
  "input",
  "output",
  "input_text",
  "output_text",
  "from_agent",
  "to_agent",
  "function_input",
  "function_output",
]);

/** Native OpenAI Agents tracing processor that emits ixway-compatible OTLP/HTTP. */
export class IxwayAgentsProcessor implements TracingProcessor {
  private readonly traces = new Map<string, Json>();
  private tail: Promise<void> = Promise.resolve();
  private failure: unknown;

  constructor(private readonly options: IxwayAgentsOptions) {}

  async onTraceStart(trace: NativeTrace): Promise<void> {
    const payload = exported(trace);
    const traceId = field(payload, trace, "trace_id", "traceId");
    if (traceId) {
      this.traces.set(String(traceId), {
        workflowName: field(payload, trace, "workflow_name", "name"),
        groupId: field(payload, trace, "group_id", "groupId"),
        metadata: mapping(field(payload, trace, "metadata")),
      });
    }
  }

  async onTraceEnd(trace: NativeTrace): Promise<void> {
    const payload = exported(trace);
    const traceId = field(payload, trace, "trace_id", "traceId");
    if (traceId) this.traces.delete(String(traceId));
  }

  async onSpanStart(_span: NativeSpan): Promise<void> {}

  async onSpanEnd(span: NativeSpan): Promise<void> {
    const payload = exported(span);
    const traceId = field(payload, span, "trace_id", "traceId");
    const spanId = field(payload, span, "span_id", "spanId", "id");
    const startedAt = field(payload, span, "started_at", "startedAt");
    const endedAt = field(payload, span, "ended_at", "endedAt");
    if (!traceId || !spanId || !startedAt || !endedAt) return;

    const projection = this.traces.get(String(traceId)) ?? {};
    this.tail = this.tail
      .then(async () => this.send(await this.otlpSpan(payload, span, projection)))
      .catch((error: unknown) => {
        this.failure ??= error;
      });
  }

  async forceFlush(): Promise<void> {
    await this.tail;
    if (this.failure) {
      const error = this.failure;
      this.failure = undefined;
      throw error;
    }
  }

  async shutdown(_timeout?: number): Promise<void> {
    await this.forceFlush();
  }

  private async otlpSpan(payload: Json, span: NativeSpan, traceProjection: Json): Promise<Json> {
    const spanData = mapping(field(payload, span, "span_data", "spanData"));
    const spanType = String(spanData.type ?? spanData.kind ?? "custom");
    const spanName = String(spanData.name ?? spanData.agent_name ?? spanData.agentName ?? spanType);
    const metadata = mapping(traceProjection.metadata);
    const parentId = field(payload, span, "parent_id", "parentId", "parent_span_id");
    const error = mapping(field(payload, span, "error"));
    const traceId = await otelId(String(field(payload, span, "trace_id", "traceId")), 16);
    const spanId = await otelId(String(field(payload, span, "span_id", "spanId", "id")), 8);
    const parentSpanId = parentId ? await otelId(String(parentId), 8) : "";

    const attrs: Json = compact({
      "openai.agents.span.type": spanType,
      "openai.agents.workflow.name": traceProjection.workflowName,
      "openai.agents.group.id": traceProjection.groupId,
      "openai.agents.agent.name": spanData.agent_name ?? spanData.agentName,
      "openai.agents.tool.name": ["function", "tool"].includes(spanType) ? spanData.name : undefined,
      "openai.agents.model": spanData.model,
      "openai.agents.workflow.version": metadata.workflow_version ?? metadata.workflowVersion,
      "openai.agents.experiment.name": metadata.experiment_name ?? metadata.experimentName,
      "openai.agents.experiment.variant": metadata.experiment_variant ?? metadata.experimentVariant,
      "openai.agents.cohort": metadata.cohort,
      "openai.agents.branch": metadata.branch,
      "openai.agents.retry.attempt": metadata.retry_attempt ?? metadata.retryAttempt,
    });

    for (const [key, value] of Object.entries(spanData)) {
      if (this.options.includeContent || (!contentKeys.has(key) && scalar(value))) {
        attrs[`openai.agents.${key}`] = value;
      }
    }

    return {
      resourceSpans: [
        {
          resource: {
            attributes: attributes(compact({
              "service.name": this.options.serviceName,
              "service.version": this.options.serviceVersion,
              "deployment.environment.name": this.options.environment,
            })),
          },
          scopeSpans: [
            {
              scope: { name: "openai.agents.typescript", version: "1" },
              spans: [
                {
                  traceId,
                  spanId,
                  parentSpanId,
                  name: spanName,
                  kind: 1,
                  startTimeUnixNano: nanos(field(payload, span, "started_at", "startedAt")),
                  endTimeUnixNano: nanos(field(payload, span, "ended_at", "endedAt")),
                  attributes: attributes(attrs),
                  status: {
                    code: Object.keys(error).length > 0 ? 2 : 1,
                    message: String(error.message ?? error.error ?? ""),
                  },
                },
              ],
            },
          ],
        },
      ],
    };
  }

  private async send(payload: Json): Promise<void> {
    const response = await fetch(`${this.options.endpoint.replace(/\/$/, "")}/v1/traces`, {
      method: "POST",
      headers: {
        authorization: `Bearer ${this.options.credential}`,
        "content-type": "application/json",
      },
      body: JSON.stringify(payload),
    });
    if (![200, 201, 202].includes(response.status)) {
      throw new Error(`ixway trace ingest returned HTTP ${response.status}`);
    }
  }
}

/** Add an ixway processor without replacing the SDK's default OpenAI processor. */
export function installOpenAIAgentsProcessor(options: IxwayAgentsOptions): IxwayAgentsProcessor {
  const processor = new IxwayAgentsProcessor(options);
  addTraceProcessor(processor);
  return processor;
}

function exported(item: NativeTrace | NativeSpan): Json {
  const value = "export" in item && typeof item.export === "function"
    ? item.export()
    : "toJSON" in item && typeof item.toJSON === "function"
      ? item.toJSON()
      : {};
  return mapping(value);
}

function field(payload: Json, item: object, ...names: string[]): unknown {
  const native = item as unknown as Json;
  for (const name of names) {
    if (payload[name] !== undefined && payload[name] !== null) return payload[name];
    if (native[name] !== undefined && native[name] !== null) return native[name];
  }
  return undefined;
}

function mapping(value: unknown): Json {
  return value !== null && typeof value === "object" && !Array.isArray(value) ? value as Json : {};
}

async function otelId(value: string, bytes: number): Promise<string> {
  const candidate = value.split("_").at(-1) ?? value;
  if (candidate.length === bytes * 2 && /^[0-9a-f]+$/i.test(candidate)) return candidate.toLowerCase();
  const digest = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(value));
  return Array.from(new Uint8Array(digest).slice(0, bytes), (item) => item.toString(16).padStart(2, "0")).join("");
}

function nanos(value: unknown): string {
  const milliseconds = value instanceof Date ? value.getTime() : Date.parse(String(value));
  if (!Number.isFinite(milliseconds)) throw new Error(`invalid Agents span timestamp: ${String(value)}`);
  return (BigInt(Math.trunc(milliseconds)) * 1_000_000n).toString();
}

function attributes(values: Json): Json[] {
  return Object.entries(values).map(([key, value]) => ({ key, value: anyValue(value) }));
}

function anyValue(value: unknown): Json {
  if (typeof value === "boolean") return { boolValue: value };
  if (typeof value === "bigint" || typeof value === "number" && Number.isInteger(value)) {
    return { intValue: String(value) };
  }
  if (typeof value === "number") return { doubleValue: value };
  if (Array.isArray(value)) return { arrayValue: { values: value.map(anyValue) } };
  if (value !== null && typeof value === "object") {
    return { kvlistValue: { values: attributes(value as Json) } };
  }
  return { stringValue: String(value) };
}

function compact(values: Json): Json {
  return Object.fromEntries(Object.entries(values).filter(([, value]) => value !== undefined && value !== null));
}

function scalar(value: unknown): boolean {
  return ["string", "number", "boolean"].includes(typeof value);
}
