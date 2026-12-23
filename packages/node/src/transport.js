// Default HTTP transport: POST with fetch, never following redirects (a
// redirect could carry the bearer elsewhere). Returns {status, body}.
export async function fetchTransport(url, headers, body, { timeoutMs = 10_000 } = {}) {
  const res = await fetch(url, {
    method: 'POST',
    headers,
    body,
    redirect: 'manual',
    signal: AbortSignal.timeout(timeoutMs),
  });
  return { status: res.status, body: await res.text() };
}
