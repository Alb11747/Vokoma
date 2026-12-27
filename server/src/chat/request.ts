// Do not propagate URLs, credentials or upstream response bodies to logs.
export async function request(
  fetcher: typeof fetch,
  url: URL | string,
  options: RequestInit,
  limit: number,
  empty404 = false,
) {
  const signals = [AbortSignal.timeout(15000)];
  if (options.signal) signals.push(options.signal);
  const response = await fetcher(url, {
    ...options,
    redirect: "error",
    signal: AbortSignal.any(signals),
  });
  if (!response.ok || !response.body) {
    await response.body?.cancel();
    if (empty404 && response.status === 404) return;
    throw new Error("Upstream request failed");
  }
  const chunks: Uint8Array[] = [];
  let size = 0;
  for await (const chunk of response.body) {
    size += chunk.length;
    if (size > limit) throw new Error("Upstream response too large");
    chunks.push(chunk);
  }
  return {
    bytes: Buffer.concat(chunks),
    type: response.headers.get("content-type")?.split(";")[0]?.trim(),
  };
}
export async function json(
  fetcher: typeof fetch,
  url: URL | string,
  options: RequestInit = {},
  empty404 = false,
): Promise<unknown> {
  const result = await request(
    fetcher,
    url,
    options,
    16 * 1024 * 1024,
    empty404,
  );
  if (result) return JSON.parse(result.bytes.toString());
}
