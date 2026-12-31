import { runInDurableObject } from "cloudflare:test";
import { env } from "cloudflare:workers";
import { expect, it } from "vitest";
import { auth, call, envelope } from "./helpers.ts";

it("isolates clients and reserves global capacity for owner updates", async () => {
  const limitedIp = "203.0.113.10";
  const client = env.UPLOAD_QUOTA.getByName(`client:${limitedIp}`);
  expect(await client.reserve(
    env.DAILY_CLIENT_UPLOAD_BYTES - envelope.byteLength,
    env.DAILY_CLIENT_UPLOAD_BYTES,
  )).toBe(true);

  expect((await call("/shares", { method: "POST", body: envelope }, limitedIp)).status).toBe(201);
  const refusedClient = await call("/shares", { method: "POST", body: envelope }, limitedIp);
  expect(refusedClient.status).toBe(429);
  expect(await refusedClient.json()).toEqual({ error: "rate_limited" });

  const allowedIp = "203.0.113.11";
  const created = await call("/shares", { method: "POST", body: envelope }, allowedIp);
  expect(created.status).toBe(201);
  const { id, ownerToken } = (await created.json()) as Record<string, string>;
  expect((await call(
    `/shares/${id}`,
    { method: "PUT", body: envelope, headers: auth(ownerToken) },
    allowedIp,
  )).status).toBe(200);

  const quota = env.UPLOAD_QUOTA.getByName("global");
  expect(await quota.reserve(
    env.DAILY_CREATE_UPLOAD_BYTES - 3 * envelope.byteLength,
    env.DAILY_CREATE_UPLOAD_BYTES,
  )).toBe(true);

  const refusedCreate = await call("/shares", { method: "POST", body: envelope });
  expect(refusedCreate.status).toBe(503);
  expect(await refusedCreate.json()).toEqual({ error: "quota_exceeded" });

  const update = await call(`/shares/${id}`, { method: "PUT", body: envelope, headers: auth(ownerToken) });
  expect(update.status).toBe(200);
});

it("starts each UTC day from zero", async () => {
  const quota = env.UPLOAD_QUOTA.getByName("day-change");
  await runInDurableObject(quota, (_, state) => state.storage.kv.put("usage", { day: "2026-01-01", bytes: 10 }));
  expect(await quota.reserve(10, 10)).toBe(true);
  expect(await quota.reserve(1, 10)).toBe(false);
});
