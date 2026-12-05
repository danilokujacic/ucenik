import { tokenStorage } from "@/lib/auth/token-storage";
import { ApiError, type FieldError } from "@/lib/errors";
import type { AccessTokenResponse } from "@/lib/types/api";

// `||`, not `??`: the Docker build sets NEXT_PUBLIC_* to "" when a build arg
// isn't passed, and an empty string must fall back too.
// In Kubernetes this is "/api", a relative URL: the Ingress serves the API on
// the page's own host (k8s/ucenik/values.yaml, ingress), so one image works
// on every environment's hostname.
export const API_BASE_URL = process.env.NEXT_PUBLIC_API_URL || "http://localhost:8000";

/** WebSocket base URL. NEXT_PUBLIC_WS_URL if set, else API_BASE_URL with
 * http(s) -> ws(s). A relative API_BASE_URL ("/api") is resolved against the
 * page's own origin, so https://ucenik.example.com + "/api" gives
 * wss://ucenik.example.com/api. Browser-only (reads window.location). */
export function wsBaseUrl(): string {
  const explicit = process.env.NEXT_PUBLIC_WS_URL;
  if (explicit) return explicit;
  const url = new URL(API_BASE_URL, window.location.href);
  url.protocol = url.protocol === "https:" ? "wss:" : "ws:";
  return url.href.replace(/\/$/, "");
}

// A single in-flight refresh is shared across concurrent 401s so a burst of
// requests whose access token just expired doesn't fire N refresh calls.
let refreshPromise: Promise<RefreshOutcome> | null = null;

/** Distinguishes *why* a refresh attempt didn't produce a new token -
 * "invalid" is the server explicitly rejecting the refresh token (expired,
 * revoked, malformed - a real verdict), "network" is the fetch itself never
 * completing (offline, a dropped connection, a momentary server hiccup, the
 * browser deprioritizing/aborting a background tab's request - nothing to
 * do with whether the refresh token is actually still good). Conflating the
 * two used to force-logout a user with a perfectly valid session just
 * because one refresh request happened to fail for an unrelated reason -
 * only "invalid" should ever clear stored tokens and send someone to
 * /login; "network" should surface as a retryable failure instead. */
type RefreshOutcome = { ok: true; token: string } | { ok: false; reason: "invalid" | "network" };

async function refreshAccessToken(): Promise<RefreshOutcome> {
  if (refreshPromise) return refreshPromise;

  refreshPromise = (async (): Promise<RefreshOutcome> => {
    const refreshToken = tokenStorage.getRefreshToken();
    if (!refreshToken) return { ok: false, reason: "invalid" };

    let res: Response;
    try {
      res = await fetch(`${API_BASE_URL}/auth/refresh`, {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ refresh_token: refreshToken }),
      });
    } catch {
      return { ok: false, reason: "network" };
    }

    if (!res.ok) {
      // A real HTTP response, the server explicitly saying no - this is
      // the genuine "refresh token isn't good anymore" verdict.
      return { ok: false, reason: "invalid" };
    }

    const data: AccessTokenResponse = await res.json();
    tokenStorage.setTokens(data.access_token);
    return { ok: true, token: data.access_token };
  })();

  try {
    return await refreshPromise;
  } finally {
    refreshPromise = null;
  }
}

interface RequestOptions extends Omit<RequestInit, "body"> {
  body?: unknown; // JSON-serialized unless it's already FormData
  skipAuth?: boolean; // /auth/login, /auth/refresh
  isRetry?: boolean; // internal: prevents infinite refresh loops
}

async function buildError(res: Response): Promise<ApiError> {
  const retryAfterHeader = res.headers.get("Retry-After");
  const retryAfter = retryAfterHeader ? Number(retryAfterHeader) : null;

  let body: unknown = null;
  try {
    body = await res.json();
  } catch {
    // no body / not JSON - fall through with a generic message
  }

  if (res.status === 422 && body && typeof body === "object" && Array.isArray((body as { detail?: unknown }).detail)) {
    const fieldErrors = (body as { detail: FieldError[] }).detail;
    return new ApiError(422, fieldErrors[0]?.msg ?? "Validation failed", fieldErrors, retryAfter);
  }

  const detail =
    body && typeof body === "object" && typeof (body as { detail?: unknown }).detail === "string"
      ? (body as { detail: string }).detail
      : res.statusText || "Request failed";

  return new ApiError(res.status, detail, null, retryAfter);
}

/** Low-level: performs one authorized request, transparently refreshing and
 * retrying once on 401 (spec §1/§3.7), returns the raw Response so callers
 * that need a stream (SSE) or a blob (document download) aren't forced
 * through JSON parsing. Throws ApiError on any other non-2xx status. */
export async function authorizedRequest(path: string, options: RequestOptions = {}): Promise<Response> {
  const { body, skipAuth, isRetry, headers, ...rest } = options;

  const finalHeaders = new Headers(headers);
  const isFormData = typeof FormData !== "undefined" && body instanceof FormData;

  if (body !== undefined && !isFormData) {
    finalHeaders.set("Content-Type", "application/json");
  }

  if (!skipAuth) {
    const token = tokenStorage.getAccessToken();
    if (token) finalHeaders.set("Authorization", `Bearer ${token}`);
  }

  const res = await fetch(`${API_BASE_URL}${path}`, {
    ...rest,
    headers: finalHeaders,
    body: body === undefined ? undefined : isFormData ? (body as FormData) : JSON.stringify(body),
  });

  if (res.status === 401 && !skipAuth && !isRetry) {
    const outcome = await refreshAccessToken();
    if (outcome.ok) {
      return authorizedRequest(path, { ...options, isRetry: true });
    }
    if (outcome.reason === "invalid") {
      tokenStorage.forceLogout();
      throw new ApiError(401, "Session expired. Please log in again.");
    }
    // Network-level failure refreshing - the stored refresh token may
    // still be perfectly valid, so tokens are deliberately NOT cleared
    // and the user is NOT sent to /login over what could be a momentary
    // connectivity blip. This one call still fails; the next attempt (or
    // a manual retry) gets a fair shot once the network/server recovers.
    throw new ApiError(0, "Network error - please check your connection and try again.");
  }

  if (!res.ok) {
    throw await buildError(res);
  }

  return res;
}

/** High-level: parses the JSON body. Use for every plain REST call. */
export async function apiFetch<T>(path: string, options?: RequestOptions): Promise<T> {
  const res = await authorizedRequest(path, options);
  if (res.status === 204) return undefined as T;
  return res.json() as Promise<T>;
}

export async function apiFetchBlob(path: string, options?: RequestOptions): Promise<Blob> {
  const res = await authorizedRequest(path, options);
  return res.blob();
}
