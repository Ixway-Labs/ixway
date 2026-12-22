export interface IxwayModel {
  id: string;
  ixway_ingress_dialects?: string[];
  [key: string]: unknown;
}

export interface DoctorOptions {
  dialect?: "anthropic" | "openai_chat" | "responses" | undefined;
  expectModel?: string | undefined;
  fetchImpl?: typeof fetch | undefined;
}

export interface DoctorResult {
  status: "ok";
  endpoint: string;
  version: string | null;
  contractVersion: string | null;
  dialect: string | null;
  compatibleModels: string[];
  models: IxwayModel[];
  clientPolicy: Record<string, unknown>;
  defaultModel: string | null;
}

export class IxwayDoctorError extends Error {}

/** Check discovery and the authenticated catalogue without issuing inference. */
export async function checkIxway(
  endpoint: string,
  modelKey: string,
  options: DoctorOptions = {},
): Promise<DoctorResult> {
  const fetchImpl = options.fetchImpl ?? fetch;
  const root = normalizeEndpoint(endpoint);
  if (!modelKey) throw new IxwayDoctorError("a model key is required");

  const instance = await getObject(joinEndpoint(root, "/.well-known/ixway"), {}, fetchImpl);
  if (instance.product !== "ixway") {
    throw new IxwayDoctorError("instance descriptor does not identify Ixway");
  }

  const dialects = objectValue(instance.ingress_dialects);
  if (options.dialect && !(options.dialect in dialects)) {
    throw new IxwayDoctorError(`instance does not advertise dialect ${JSON.stringify(options.dialect)}`);
  }

  // A descriptor is not permission to send the key to another route or origin.
  if ((instance.models_url ?? "/v1/models") !== "/v1/models") {
    throw new IxwayDoctorError("unsupported discovery model route; expected /v1/models");
  }
  const catalogue = await getObject(
    joinEndpoint(root, "/v1/models"),
    { "x-ixway-key": modelKey },
    fetchImpl,
  );
  if (!Array.isArray(catalogue.data)) {
    throw new IxwayDoctorError("model catalogue is missing its data list");
  }

  const models = catalogue.data.filter(isModel);
  const compatible = options.dialect
    ? models.filter((model) => model.ixway_ingress_dialects?.includes(options.dialect!))
    : models;
  const modelIds = compatible.map((model) => model.id);

  if (options.expectModel && !modelIds.includes(options.expectModel)) {
    throw new IxwayDoctorError(
      `model ${JSON.stringify(options.expectModel)} is not compatible with ${options.dialect ?? "any advertised dialect"}`,
    );
  }

  return {
    status: "ok",
    endpoint: root.toString().replace(/\/$/, ""),
    version: stringValue(instance.version),
    contractVersion: stringValue(instance.contract_version),
    dialect: options.dialect ?? null,
    compatibleModels: modelIds,
    models: compatible,
    clientPolicy: objectValue(catalogue.ixway_client),
    defaultModel: defaultModel(compatible, objectValue(catalogue.ixway_client), options.dialect),
  };
}

function defaultModel(models: IxwayModel[], policy: Record<string, unknown>, dialect?: string): string | null {
  const selected = objectValue(policy.default_profile);
  if (selected.status === "available") {
    return models.some(model => model.id === selected.id) ? stringValue(selected.id) : null;
  }
  if (selected.status === "unavailable") return null;
  const defaults = models.filter(model => Array.isArray(model.ixway_default_for) && model.ixway_default_for.includes(dialect));
  return defaults.length === 1 ? defaults[0]!.id : null;
}

async function getObject(
  url: URL,
  headers: Record<string, string>,
  fetchImpl: typeof fetch,
): Promise<Record<string, unknown>> {
  let response: Response;
  try {
    response = await fetchImpl(url, { method: "GET", headers, redirect: "error" });
  } catch (error) {
    throw new IxwayDoctorError(`GET ${url.toString()} failed: ${safeMessage(error)}`);
  }
  if (!response.ok) {
    throw new IxwayDoctorError(`GET ${url.toString()} returned HTTP ${response.status}`);
  }

  let body: unknown;
  try {
    body = await response.json();
  } catch {
    throw new IxwayDoctorError(`GET ${url.toString()} returned invalid JSON`);
  }
  if (!body || typeof body !== "object" || Array.isArray(body)) {
    throw new IxwayDoctorError(`GET ${url.toString()} returned a non-object JSON document`);
  }
  return body as Record<string, unknown>;
}

function normalizeEndpoint(endpoint: string): URL {
  let url: URL;
  try {
    url = new URL(endpoint);
  } catch {
    throw new IxwayDoctorError("endpoint must be an HTTP(S) URL");
  }
  if (!(["http:", "https:"] as string[]).includes(url.protocol) || url.username || url.password || url.search || url.hash) {
    throw new IxwayDoctorError("endpoint must be an HTTP(S) URL without credentials, query, or fragment");
  }
  if (url.protocol === "http:" && !isLocalHost(url.hostname)) {
    throw new IxwayDoctorError("plain HTTP is allowed only for loopback and private-network endpoints; use HTTPS");
  }
  if (!url.pathname.endsWith("/")) url.pathname += "/";
  return url;
}

function isLocalHost(rawHost: string): boolean {
  const host = rawHost.toLowerCase().replace(/^\[|\]$/g, '').replace(/\.$/, '');
  if (!host) return false;
  const v4 = host.match(/^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})$/);
  if (v4) return isLocalV4(Number(v4[1]!), Number(v4[2]!));
  if (host.includes(':')) {
    const mapped = host.match(/^::ffff:([0-9a-f]{1,4}):([0-9a-f]{1,4})$/);
    if (mapped) return isLocalV4(parseInt(mapped[1]!, 16) >> 8, parseInt(mapped[1]!, 16) & 255);
    return host === '::1' || /^f[cd][0-9a-f]{2}:/.test(host) || /^fe[89ab][0-9a-f]:/.test(host);
  }
  return !host.includes('.') || /\.(local|lan|internal|home\.arpa)$/.test(host);
}

function isLocalV4(a: number, b: number): boolean {
  return a === 127 || a === 10 || (a === 172 && b >= 16 && b <= 31) || (a === 192 && b === 168) || (a === 169 && b === 254);
}

function joinEndpoint(endpoint: URL, path: string): URL {
  return new URL(path.replace(/^\//, ""), endpoint);
}

function isModel(value: unknown): value is IxwayModel {
  return Boolean(value && typeof value === "object" && typeof (value as { id?: unknown }).id === "string");
}

function objectValue(value: unknown): Record<string, unknown> {
  return value && typeof value === "object" && !Array.isArray(value)
    ? value as Record<string, unknown>
    : {};
}

function stringValue(value: unknown): string | null {
  return typeof value === "string" ? value : null;
}

function safeMessage(error: unknown): string {
  return error instanceof Error ? error.message : "transport error";
}
