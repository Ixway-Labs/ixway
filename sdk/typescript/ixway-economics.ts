/** Explicit route economics and typed inference. No retries, redirects, or implicit compaction. */

/**
 * Ixway's error envelope, parsed. Every endpoint Ixway owns answers an error as
 * `{"error": {"type", "message", "details"}}`. Branch on `type` and the HTTP
 * status; show `message` to a person and never parse it.
 */
export type IxwayError = {
  type: string;
  message: string | null;
  details: Record<string, unknown>;
};

/**
 * The envelope in a decoded body, or null. A server released before the
 * envelope answered some errors with a bare code (`{"error": "not_found"}`),
 * which is read as the type.
 */
export function parseError(body: unknown): IxwayError | null {
  if (typeof body !== 'object' || body === null || !('error' in body)) return null;
  const error: unknown = body.error;
  if (typeof error === 'string') return {type: error, message: null, details: {}};
  if (typeof error !== 'object' || error === null) return null;
  const {type, message, details} = error as Record<string, unknown>;
  if (typeof type !== 'string') return null;
  return {
    type,
    message: typeof message === 'string' ? message : null,
    details: typeof details === 'object' && details !== null && !Array.isArray(details)
      ? details as Record<string, unknown>
      : {},
  };
}

export type EconomicsResult = {
  status: number;
  data: unknown;
  /** The parsed error envelope on an HTTP error; null on success. */
  error: IxwayError | null;
  requestId: string | null;
  receiptUrl: string | null;
  receiptToken: string | null;
};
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

export class EconomicsClient {
  private readonly origin: string;
  constructor(endpoint: string, private readonly key: string, private readonly timeoutMs = 10000) {
    const url = new URL(endpoint);
    if (!['http:', 'https:'].includes(url.protocol) || url.username || url.password || url.search || url.hash || (url.pathname !== '/' && url.pathname !== '') || !key)
      throw new Error('An instance origin and model key are required');
    if (url.protocol === 'http:' && !isLocalHost(url.hostname))
      throw new Error('Plain HTTP is allowed only for loopback and private-network instances; use HTTPS');
    this.origin = url.origin;
  }
  quote(payload: Record<string, unknown>) { return this.request('/v1/ixway/quotes', payload); }
  models() { return this.request('/v1/ixway/system-one/models'); }
  advice(payload: Record<string, unknown>) { return this.request('/v1/ixway/compaction-advice', payload); }
  receipt(id: string, token?: string) {
    return this.request('/v1/ixway/requests/' + encodeURIComponent(id), undefined, token ? {'x-ixway-receipt-token': token} : {});
  }
  evaluate(payload: Record<string, unknown>, quote?: string, maxCostUsd?: string) {
    const headers: Record<string, string> = {};
    if (quote) headers['x-ixway-quote'] = quote;
    if (maxCostUsd) headers['x-ixway-max-cost-usd'] = maxCostUsd;
    return this.request('/v1/systemone', payload, headers);
  }
  private async request(path: string, payload?: Record<string, unknown>, extra: Record<string, string> = {}): Promise<EconomicsResult> {
    const response = await fetch(this.origin + path, {
      method: payload === undefined ? 'GET' : 'POST',
      headers: {...extra, 'x-ixway-key': this.key, 'content-type': 'application/json'},
      ...(payload === undefined ? {} : {body: JSON.stringify(payload)}),
      redirect: 'error', signal: AbortSignal.timeout(this.timeoutMs)
    });
    const body: unknown = await response.json();
    // Preserve HTTP status, including 202 and all error bodies. Transport errors
    // propagate: the caller must treat an interrupted evaluation as ambiguous.
    return {status: response.status,
      data: typeof body === 'object' && body !== null && 'data' in body ? body.data : body,
      error: response.status >= 400 ? parseError(body) : null,
      requestId: response.headers.get('x-ixway-request-id'),
      receiptUrl: response.headers.get('x-ixway-receipt-url'),
      receiptToken: response.headers.get('x-ixway-receipt-token')};
  }
}
