import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { mkdtemp, rm, symlink } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test from "node:test";

import { checkIxway, IxwayDoctorError } from "@ixway/client/doctor";

test("the installed ixway-doctor command reports usage", async (t) => {
  const directory = await mkdtemp(join(tmpdir(), "ixway-doctor-"));
  t.after(() => rm(directory, { recursive: true, force: true }));
  const bin = join(directory, "ixway-doctor");
  await symlink(new URL("../dist/ixway-doctor.js", import.meta.url), bin);

  const result = spawnSync(process.execPath, [bin], { encoding: "utf8" });
  assert.equal(result.status, 2);
  assert.match(result.stderr, /usage: ixway-doctor/);
});

test("filters catalogue entries without making an inference request", async () => {
  const requests = [];
  const fetchImpl = async (url, init) => {
    requests.push({ url: url.toString(), init });
    if (url.pathname === "/.well-known/ixway") {
      return Response.json({
        product: "ixway",
        version: "2026.8.0",
        contract_version: "1",
        models_url: "/v1/models",
        ingress_dialects: { anthropic: {}, responses: {} },
      });
    }
    return Response.json({
      ixway_client: {default_profile: {id: "all", status: "available"}, batches: {enabled: true}},
      data: [
        { id: "all", ixway_ingress_dialects: ["anthropic", "responses"] },
        { id: "anthropic-only", ixway_ingress_dialects: ["anthropic"] },
      ],
    });
  };

  const result = await checkIxway("https://ixway.example", "ixk_secret", {
    dialect: "responses",
    expectModel: "all",
    fetchImpl,
  });

  assert.deepEqual(result.compatibleModels, ["all"]);
  assert.equal(result.defaultModel, "all");
  assert.equal(result.clientPolicy.batches.enabled, true);
  assert.equal(result.models[0].id, "all");
  assert.equal(requests.length, 2);
  assert.deepEqual(requests[0].init.headers, {});
  assert.equal(requests[1].init.headers["x-ixway-key"], "ixk_secret");
  assert.equal(JSON.stringify(result).includes("ixk_secret"), false);
});

test("fails closed when an expected model is absent", async () => {
  const responses = [
    Response.json({
      product: "ixway",
      models_url: "/v1/models",
      ingress_dialects: { responses: {} },
    }),
    Response.json({ data: [] }),
  ];

  await assert.rejects(
    checkIxway("https://ixway.example", "ixk_secret", {
      dialect: "responses",
      expectModel: "missing",
      fetchImpl: async () => responses.shift(),
    }),
    IxwayDoctorError,
  );
});

test("refuses a models_url that leaves /v1/models and never sends the key", async () => {
  for (const bad of ["https://evil.example/v1/models", "@evil.example/x", "//evil.example/v1/models", "/v2/models"]) {
    const requests = [];
    const fetchImpl = async (url, init) => {
      requests.push({ url: url.toString(), init });
      return Response.json({ product: "ixway", models_url: bad });
    };
    await assert.rejects(checkIxway("https://ixway.example", "ixk_secret", { fetchImpl }), IxwayDoctorError);
    assert.equal(requests.length, 1);
    assert.equal(requests[0].init.headers["x-ixway-key"], undefined);
  }
});

test("allows plain HTTP only for loopback and private-network hosts and refuses redirects", async () => {
  const never = async () => { throw new Error("no request expected"); };
  for (const endpoint of ["http://ixway.example", "http://8.8.8.8:4000", "http://172.32.0.1:4000", "http://172.15.0.1:4000", "http://192.169.1.1:4000", "http://[2001:db8::1]:4000", "http://evil.localhost.example.com"]) {
    await assert.rejects(checkIxway(endpoint, "ixk_secret", { fetchImpl: never }), IxwayDoctorError);
  }
  for (const endpoint of ["http://localhost:4000", "http://127.0.0.1:4000", "http://[::1]:4000", ...["http://10.0.0.5:4000", "http://172.16.0.9:4000", "http://172.31.255.1:4000", "http://192.168.1.5:4000", "http://169.254.1.1:4000", "http://[fd12::1]:4000", "http://[fe80::1]:4000", "http://nas:4000", "http://ixway.local:4000", "http://box.lan:4000", "http://svc.internal:4000", "http://x.home.arpa:4000"]]) {
    await assert.rejects(
      checkIxway(endpoint, "ixk_secret", { fetchImpl: async () => Response.json({ product: "other" }) }),
      /does not identify/,
    );
  }
  const inits = [];
  await checkIxway("https://ixway.example", "ixk_secret", {
    fetchImpl: async (url, init) => {
      inits.push(init);
      return url.pathname === "/.well-known/ixway" ? Response.json({ product: "ixway" }) : Response.json({ data: [] });
    },
  });
  assert.ok(inits.every((init) => init.redirect === "error"));
});
