import assert from "node:assert/strict";
import test from "node:test";
import { setTraceProcessors, withCustomSpan, withTrace } from "@openai/agents";
import { IxwayAgentsProcessor } from "../dist/ixway-openai-agents.js";

test("flushing a just-ended Agents trace waits for its OTLP export", async (t) => {
  const payloads = [];
  t.mock.method(globalThis, "fetch", async (_url, options) => {
    payloads.push(JSON.parse(options.body));
    return new Response(null, { status: 200 });
  });

  const processor = new IxwayAgentsProcessor({
    endpoint: "http://127.0.0.1:4318",
    credential: "test-only",
    serviceName: "sdk-test",
  });
  setTraceProcessors([processor]);
  t.after(() => setTraceProcessors([]));

  await withTrace("example workflow", async () => {
    await withCustomSpan(async () => {}, { data: { name: "example span" } });
  });
  await processor.forceFlush();

  assert.equal(payloads.length, 1);
  const { spans } = payloads[0].resourceSpans[0].scopeSpans[0];
  assert.equal(spans.length, 1);
});
