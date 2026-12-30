/// <reference types="vite/client" />
import { convexTest } from "convex-test";
import { afterEach, expect, test, vi } from "vitest";
import { api, internal } from "./_generated/api";
import schema from "./schema";

const modules = import.meta.glob(["./**/*.{ts,js}", "!./**/*.test.ts"]);

afterEach(() => { vi.useRealTimers(); });

async function signedIn() {
  const t = convexTest(schema, modules);
  const userId = await t.run((ctx) => ctx.db.insert("users", { name: "Mike" }));
  return { t, client: t.withIdentity({ subject: userId }) };
}

const rows = (t: ReturnType<typeof convexTest>) =>
  t.run((ctx) => ctx.db.query("placeData").collect());

test("warming queues each place once and starts a single worker", async () => {
  vi.useFakeTimers();
  const { t, client } = await signedIn();
  await client.mutation(internal.places.enqueue, { osmIds: [3, 1, 2, 1] });
  await client.mutation(internal.places.enqueue, { osmIds: [2, 4] });
  const all = await rows(t);
  const places = all.filter((r) => r.osmId > 0);
  expect(places.map((r) => r.osmId).sort()).toEqual([1, 2, 3, 4]);
  expect(places.every((r) => r.queuedAt !== undefined && r.attempts === 0)).toBe(true);
  // One worker heartbeat, however many lists arrive.
  expect(all.filter((r) => r.osmId === -1)).toHaveLength(1);
});

test("the worker takes places one at a time, oldest first, then stops", async () => {
  vi.useFakeTimers();
  const { t, client } = await signedIn();
  await client.mutation(internal.places.enqueue, { osmIds: [7] });
  // Moves the clock without running the scheduled worker, which would go to OSM.
  vi.setSystemTime(Date.now() + 10);
  await client.mutation(internal.places.enqueue, { osmIds: [5] });
  const first = await t.mutation(internal.places.claimNext, {});
  expect(first).toMatchObject({ kind: "fetch", osmId: 7 });
  const second = await t.mutation(internal.places.claimNext, {});
  expect(second).toMatchObject({ kind: "fetch", osmId: 5 });
  // Each stays on the queue until its fetch finishes, in case the worker dies mid-fetch.
  for (const [osmId, next] of [[7, first], [5, second]] as const) {
    if (next.kind !== "fetch") throw new Error("expected a fetch");
    const file = await t.run((ctx) => ctx.storage.store(new Blob(["{}"])));
    expect(await t.mutation(internal.places.finish, { osmId, lease: next.lease, name: "Done", file })).toBe(true);
  }
  expect(await t.mutation(internal.places.claimNext, {})).toEqual({ kind: "done" });
  const worker = (await rows(t)).find((r) => r.osmId === -1);
  expect(worker?.fetchingAt).toBeUndefined();
});

test("a failed warm backs off and is retried for about a day, then left for places:get", async () => {
  vi.useFakeTimers();
  const { t, client } = await signedIn();
  await client.mutation(internal.places.enqueue, { osmIds: [9] });
  const hour = 60 * 60_000;
  for (const wait of [60_000, 5 * 60_000, 30 * 60_000, 2 * hour, 4 * hour, 8 * hour, 8 * hour]) {
    const next = await t.mutation(internal.places.claimNext, {});
    expect(next.kind).toBe("fetch");
    if (next.kind !== "fetch") return;
    await t.mutation(internal.places.finish, { osmId: 9, lease: next.lease });
    expect((await rows(t)).find((r) => r.osmId === 9)?.queuedAt).toBe(Date.now() + wait);
    const waiting = await t.mutation(internal.places.claimNext, {});
    // The worker wakes at least every minute meanwhile, for anything queued since.
    expect(waiting).toEqual({ kind: "wait", ms: Math.min(wait, 60_000) });
    vi.setSystemTime(Date.now() + wait);
  }
  const last = await t.mutation(internal.places.claimNext, {});
  if (last.kind !== "fetch") throw new Error("expected a final attempt");
  await t.mutation(internal.places.finish, { osmId: 9, lease: last.lease });
  expect(await t.mutation(internal.places.claimNext, {})).toEqual({ kind: "done" });
  const row = (await rows(t)).find((r) => r.osmId === 9);
  expect([row?.queuedAt, row?.attempts, row?.fetchingAt]).toEqual([undefined, undefined, undefined]);
});

test("a place queued while the worker waits out another's retry isn't left behind it for half an hour", async () => {
  vi.useFakeTimers();
  const { t, client } = await signedIn();
  await client.mutation(internal.places.enqueue, { osmIds: [9] });
  // Its last try failed, so it waits half an hour for the next.
  await t.run(async (ctx) => {
    const row = await ctx.db.query("placeData").withIndex("by_osm", (q) => q.eq("osmId", 9)).unique();
    await ctx.db.patch("placeData", row!._id, { queuedAt: Date.now() + 30 * 60_000, attempts: 3 });
  });
  const waiting = await t.mutation(internal.places.claimNext, {});
  if (waiting.kind !== "wait") throw new Error("expected the worker to wait");
  // Meanwhile someone opens the app near another suburb. A second worker can't start
  // while this one's heartbeat is ahead, so this one has to wake in time to see it.
  await client.mutation(internal.places.enqueue, { osmIds: [5] });
  expect(waiting.ms).toBeLessThanOrEqual(60_000);
  vi.setSystemTime(Date.now() + waiting.ms);
  expect(await t.mutation(internal.places.claimNext, {})).toMatchObject({ kind: "fetch", osmId: 5 });
});

test("a place that's used up its retries isn't queued again by every warm, until a day later", async () => {
  vi.useFakeTimers();
  const { t, client } = await signedIn();
  await client.mutation(internal.places.enqueue, { osmIds: [9] });
  for (let attempt = 1; attempt <= 8; attempt++) {
    const next = await t.mutation(internal.places.claimNext, {});
    if (next.kind !== "fetch") throw new Error(`expected try ${attempt}`);
    await t.mutation(internal.places.finish, { osmId: 9, lease: next.lease });
    if (attempt < 8) vi.setSystemTime(Date.now() + 8 * 60 * 60_000);
  }
  expect(await t.mutation(internal.places.claimNext, {})).toEqual({ kind: "done" });
  // Someone nearby opens the app again: it's been given up on, so it's left for places:get.
  await client.mutation(internal.places.enqueue, { osmIds: [9] });
  expect((await rows(t)).find((r) => r.osmId === 9)?.queuedAt).toBeUndefined();
  vi.setSystemTime(Date.now() + 24 * 60 * 60_000);
  await client.mutation(internal.places.enqueue, { osmIds: [9] });
  expect((await rows(t)).find((r) => r.osmId === 9)?.queuedAt).toBeDefined();
});

test("a place someone is already fetching waits instead of a second Overpass query", async () => {
  vi.useFakeTimers();
  const { t, client } = await signedIn();
  await t.mutation(internal.places.claim, { osmId: 11 });
  await client.mutation(internal.places.enqueue, { osmIds: [11] });
  expect(await t.mutation(internal.places.claimNext, {})).toEqual({ kind: "skip" });
  const row = (await rows(t)).find((r) => r.osmId === 11);
  expect(row?.queuedAt).toBe(Date.now() + 30_000);
});

test("places:get answers from the cache, but only so many times a minute", async () => {
  vi.useFakeTimers();
  const { t, client } = await signedIn();
  const file = await t.run((ctx) => ctx.storage.store(new Blob(["{}"])));
  await t.run((ctx) => ctx.db.insert("placeData", { osmId: 21, name: "Home", fetchedAt: Date.now(), version: 2, file }));
  for (let i = 0; i < 30; i++) {
    const cached = await client.action(api.places.get, { osmId: 21 });
    expect(cached.url).toBeTruthy();
    expect(cached.version).toBe(2);
  }
  await expect(client.action(api.places.get, { osmId: 21 })).rejects.toThrow(/Too many/);
  // Warming counts towards the same limit.
  await expect(client.action(api.places.warm, { osmIds: [22] })).rejects.toThrow(/Too many/);
  vi.setSystemTime(Date.now() + 60_000);
  expect((await client.action(api.places.get, { osmId: 21 })).url).toBeTruthy();
});

test("each user has their own limit", async () => {
  vi.useFakeTimers();
  const { t, client } = await signedIn();
  const other = t.withIdentity({ subject: await t.run((ctx) => ctx.db.insert("users", { name: "Seth" })) });
  for (let i = 0; i < 30; i++) await client.mutation(internal.places.allowCall, {});
  await expect(client.mutation(internal.places.allowCall, {})).rejects.toThrow(/Too many/);
  await other.mutation(internal.places.allowCall, {});
  await expect(t.mutation(internal.places.allowCall, {})).rejects.toThrow(/Not signed in/);
});

test("only one Overpass query runs at a time, and a crashed one frees the slot", async () => {
  vi.useFakeTimers();
  const { t } = await signedIn();
  const first = Date.now();
  expect(await t.mutation(internal.places.takeOverpass, { lease: first })).toBe(0);
  expect(await t.mutation(internal.places.takeOverpass, { lease: first + 1 })).toBeGreaterThan(0);
  // Releasing someone else's lease does nothing.
  await t.mutation(internal.places.releaseOverpass, { lease: first + 1 });
  expect(await t.mutation(internal.places.takeOverpass, { lease: first + 2 })).toBeGreaterThan(0);
  await t.mutation(internal.places.releaseOverpass, { lease: first });
  expect(await t.mutation(internal.places.takeOverpass, { lease: first + 3 })).toBe(0);
  // It's held for one request, so a crash frees it once that request's time is up.
  vi.setSystemTime(first + 3 + 3 * 60 * 1000 + 1);
  expect(await t.mutation(internal.places.takeOverpass, { lease: Date.now() })).toBe(0);
});

test("background work lets someone opening a place have the slot next (WALKIES-B)", async () => {
  vi.useFakeTimers();
  const { t } = await signedIn();
  const background = Date.now();
  expect(await t.mutation(internal.places.takeOverpass, { lease: background })).toBe(0);
  // Someone opening a place asks while the warm queue's request is running.
  expect(await t.mutation(internal.places.takeOverpass, { lease: background + 1, interactive: true })).toBeGreaterThan(0);
  await t.mutation(internal.places.releaseOverpass, { lease: background });
  // The warm queue's next request waits, and they go first.
  expect(await t.mutation(internal.places.takeOverpass, { lease: background + 2 })).toBeGreaterThan(0);
  expect(await t.mutation(internal.places.takeOverpass, { lease: background + 3, interactive: true })).toBe(0);
  await t.mutation(internal.places.releaseOverpass, { lease: background + 3 });
  // Their download's next tile doesn't step aside for someone else waiting: one finishes first.
  expect(await t.mutation(internal.places.takeOverpass, { lease: background + 4, interactive: true })).toBe(0);
  expect(await t.mutation(internal.places.takeOverpass, { lease: background + 5, interactive: true })).toBeGreaterThan(0);
  await t.mutation(internal.places.releaseOverpass, { lease: background + 4 });
  expect(await t.mutation(internal.places.takeOverpass, { lease: background + 6, interactive: true })).toBe(0);
  await t.mutation(internal.places.releaseOverpass, { lease: background + 6 });
  // Once nobody has asked for a few seconds, background work carries on.
  vi.setSystemTime(Date.now() + 5000);
  expect(await t.mutation(internal.places.takeOverpass, { lease: Date.now() })).toBe(0);
});

// A real timer, for letting the action run between steps of the fake clock.
const realTimeout = globalThis.setTimeout.bind(globalThis);
const realTick = () => new Promise((resolve) => realTimeout(resolve, 2));

test("someone opening a place waits out another place's download rather than giving up after 45 s (WALKIES-B)", async () => {
  vi.useFakeTimers();
  const { t, client } = await signedIn();
  stubOSM(() => overpassAnswer);
  // Another place's download has the slot, as Santa Clara's did when Sunnyvale was opened.
  const other = Date.now();
  await t.mutation(internal.places.takeOverpass, { lease: other });
  let outcome: { url: string } | Error | undefined;
  void client.action(api.places.get, { osmId: 9 }).then((r) => { outcome = r; }, (e: Error) => { outcome = e; });
  const wait = async (seconds: number) => {
    for (let s = 0; s < seconds && !outcome; s++) { await realTick(); await vi.advanceTimersByTimeAsync(1000); }
  };
  await wait(90);
  expect(outcome).toBeUndefined();
  await t.mutation(internal.places.releaseOverpass, { lease: other });
  await wait(10);
  expect(outcome).toMatchObject({ url: expect.any(String) });
});

test("a tiled download holds the slot for each request, so someone opening a place can go between them", async () => {
  const { t } = await signedIn();
  const slot = () => t.run((ctx) => ctx.db.query("placeData").withIndex("by_osm", (q) => q.eq("osmId", -2)).unique());
  const queries: string[] = [];
  let heldDuring = 0;
  let cutIn: number | undefined;
  vi.stubGlobal("fetch", async (_input: string | URL, init?: RequestInit) => {
    const query = new URLSearchParams(String(init?.body ?? "")).get("data") ?? "";
    queries.push(query);
    if ((await slot())?.fetchingAt !== undefined) heldDuring++;
    if (queries.length === 1) {
      // Someone opens a place while the first request is running: busy, so they wait.
      expect(await t.mutation(internal.places.takeOverpass, { lease: Date.now(), interactive: true })).toBeGreaterThan(0);
      // The whole suburb is too heavy, so it's split into quarters.
      return new Response("error", { status: 504 });
    }
    return Response.json(footway(queries.length, query));
  });
  // They keep asking, and get in before the warm queue's quarters.
  const waiting = (async () => {
    while (queries.length === 0) await realTick();
    while (true) {
      const lease = Date.now();
      if (await t.mutation(internal.places.takeOverpass, { lease, interactive: true }) === 0) {
        cutIn = queries.length;
        await t.mutation(internal.places.releaseOverpass, { lease });
        return;
      }
      await new Promise((resolve) => realTimeout(resolve, 50));
    }
  })();
  const file = await t.action(internal.placeStreets.download, { boundary: JSON.stringify(square), deadline: Date.now() + 9 * 60 * 1000 });
  await waiting;
  expect(cutIn).toBe(1);
  expect(queries).toHaveLength(5);
  expect(heldDuring).toBe(5);
  expect(file).toBeDefined();
  expect((await slot())?.fetchingAt).toBeUndefined();
}, 20_000);

test("the slot never shows up as a place on the warm queue", async () => {
  vi.useFakeTimers();
  const { t, client } = await signedIn();
  await t.mutation(internal.places.takeOverpass, { lease: Date.now() });
  await client.mutation(internal.places.enqueue, { osmIds: [] });
  expect(await t.mutation(internal.places.claimNext, {})).toEqual({ kind: "done" });
});

test("streets cached by an older version are fetched again and can all be requeued", async () => {
  vi.useFakeTimers();
  const { t } = await signedIn();
  const file = await t.run((ctx) => ctx.storage.store(new Blob(["{}"])));
  await t.run(async (ctx) => {
    await ctx.db.insert("placeData", { osmId: 31, name: "Old", fetchedAt: Date.now(), version: 1, file });
    await ctx.db.insert("placeData", { osmId: 32, name: "Current", fetchedAt: Date.now(), version: 2, file });
    await ctx.db.insert("placeData", { osmId: 33, name: "Never fetched", fetchedAt: 0, version: 2 });
  });
  // Opening an old place fetches it again rather than handing over the old file.
  expect(await t.mutation(internal.places.claim, { osmId: 31 })).toMatchObject({ kind: "fetch" });
  expect(await t.mutation(internal.places.claim, { osmId: 32 })).toMatchObject({ kind: "ready" });
  await t.run(async (ctx) => {
    const row = (await ctx.db.query("placeData").collect()).find((r) => r.osmId === 31)!;
    await ctx.db.patch("placeData", row._id, { fetchingAt: undefined });
  });
  expect(await t.mutation(internal.places.requeueMissing, {})).toEqual({ queued: 2 });
  const queued = (await rows(t)).filter((r) => r.osmId > 0 && r.queuedAt !== undefined).map((r) => r.osmId).sort();
  expect(queued).toEqual([31, 33]);
});

// Answers Nominatim with a small square suburb and Overpass with `overpass`, or a 500.
function stubOSM(overpass: (endpoint: string, query: string) => unknown) {
  const calls: string[] = [];
  vi.stubGlobal("fetch", async (input: string | URL, init?: RequestInit) => {
    const url = String(input);
    calls.push(url);
    if (url.includes("nominatim")) {
      const ring = [[115, -33], [115.01, -33], [115.01, -33.01], [115, -33.01], [115, -33]];
      return Response.json([{ osm_type: "relation", osm_id: 9, name: "Tiny", geojson: { type: "Polygon", coordinates: [ring] } }]);
    }
    const body = overpass(url, new URLSearchParams(String(init?.body ?? "")).get("data") ?? "");
    if (typeof body === "number") return new Response("error", { status: body });
    return body === undefined ? new Response("busy", { status: 500 }) : Response.json(body);
  });
  return calls;
}
afterEach(() => { vi.unstubAllGlobals(); });

const overpassAnswer = {
  elements: [
    { type: "way", tags: { highway: "residential", foot: "yes", name: "Queen St" }, geometry: [{ lat: -33.0011111111, lon: 115.001 }, { lat: -33.002, lon: 115.002 }] },
    { type: "way", tags: { highway: "motorway" }, geometry: [{ lat: -33.003, lon: 115.003 }, { lat: -33.004, lon: 115.004 }] },
  ],
};

test("the Overpass response is parsed and stored by a Node action, falling back to the second server", async () => {
  // Node actions get far more memory than the default runtime's 64 MB, which a big
  // suburb's `out geom` response ran out of (WALKIES-6).
  const source = import.meta.glob<string>("./placeStreets.ts", { eager: true, query: "?raw", import: "default" });
  expect(Object.values(source)[0]).toMatch(/^"use node";/);
  const { t } = await signedIn();
  const calls = stubOSM((url) => url.includes("overpass-api.de") ? undefined : overpassAnswer);
  const boundary = [[[[115, -33], [115.01, -33], [115.01, -33.01], [115, -33]]]];
  const file = await t.action(internal.placeStreets.download, { boundary: JSON.stringify(boundary), deadline: Date.now() + 9 * 60 * 1000 });
  const stored = await t.run(async (ctx) => JSON.parse(await (await ctx.storage.get(file))!.text()));
  expect(stored).toEqual({ boundary, ways: [{ highway: "residential", foot: "yes", points: [[-33.001111, 115.001], [-33.002, 115.002]] }] });
  expect(calls).toHaveLength(2);
});

test("places:get fetches and caches a place it hasn't got", async () => {
  vi.useFakeTimers();
  const { t, client } = await signedIn();
  stubOSM(() => overpassAnswer);
  const cached = await client.action(api.places.get, { osmId: 9 });
  expect(cached.url).toBeTruthy();
  const row = (await rows(t)).find((r) => r.osmId === 9);
  expect(row).toMatchObject({ name: "Tiny", version: 2 });
  expect(row?.file).toBeDefined();
  expect(row?.fetchingAt).toBeUndefined();
});

const expired = 61 * 24 * 60 * 60 * 1000;

test("places:get hands over an expired copy straight away and refreshes it behind, even with Overpass down", async () => {
  vi.useFakeTimers();
  const { t, client } = await signedIn();
  const calls = stubOSM(() => undefined);
  const file = await t.run((ctx) => ctx.storage.store(new Blob(["old"])));
  const fetchedAt = Date.now() - expired;
  await t.run((ctx) => ctx.db.insert("placeData", { osmId: 9, name: "Tiny", fetchedAt, version: 2, file }));
  expect(await client.action(api.places.get, { osmId: 9 })).toMatchObject({ fetchedAt, version: 2 });
  expect(calls).toEqual([]);
  expect((await rows(t)).find((r) => r.osmId === 9)).toMatchObject({ queuedAt: Date.now(), attempts: 0, file });
  // The refresh fails: the old copy is kept, still handed over, and tried again later.
  await t.action(internal.places.drain, {});
  expect((await rows(t)).find((r) => r.osmId === 9)).toMatchObject({ queuedAt: Date.now() + 60_000, attempts: 1, file });
  expect((await client.action(api.places.get, { osmId: 9 })).fetchedAt).toBe(fetchedAt);
  // Asking for it doesn't jump the wait or start its tries again.
  expect((await rows(t)).find((r) => r.osmId === 9)).toMatchObject({ queuedAt: Date.now() + 60_000, attempts: 1 });
});

test("a refreshed place's old file stays a while, for a phone that was just given its URL", async () => {
  vi.useFakeTimers();
  const { t, client } = await signedIn();
  stubOSM(() => overpassAnswer);
  const file = await t.run((ctx) => ctx.storage.store(new Blob(["old"])));
  await t.run((ctx) => ctx.db.insert("placeData", { osmId: 9, name: "Tiny", fetchedAt: Date.now() - expired, version: 2, file }));
  await client.action(api.places.get, { osmId: 9 });
  await t.action(internal.places.drain, {});
  const row = (await rows(t)).find((r) => r.osmId === 9);
  expect(row?.file).not.toBe(file);
  expect(row?.fetchedAt).toBe(Date.now());
  expect(await t.run((ctx) => ctx.storage.getUrl(file))).not.toBeNull();
  // Nobody can save a walk or place over it meanwhile, which would delete it early.
  await expect(client.mutation(api.sync.savePlace, { gridVersion: 2, clientId: "p", name: "Mine", createdAt: 1, updatedAt: 1, file })).rejects.toThrow("already in use");
  const jobs = await t.run((ctx) => ctx.db.system.query("_scheduled_functions").collect());
  expect(jobs.find((job) => job.name.includes("deleteReplacedFile"))).toMatchObject({ scheduledTime: Date.now() + 15 * 60_000, args: [{ file }] });
  await t.mutation(internal.places.deleteReplacedFile, { file });
  expect(await t.run((ctx) => ctx.storage.getUrl(file))).toBeNull();
});

test("a place that fails while someone's adding it goes on the queue, and is there when they try again", async () => {
  vi.useFakeTimers();
  const { t, client } = await signedIn();
  let down = true;
  const calls = stubOSM(() => down ? undefined : overpassAnswer);
  await expect(client.action(api.places.get, { osmId: 9 })).rejects.toThrow(/OSM returned 500/);
  expect((await rows(t)).find((r) => r.osmId === 9)).toMatchObject({ queuedAt: Date.now() + 60_000, attempts: 1 });
  // The queue was idle, so its worker has to be started.
  expect((await rows(t)).find((r) => r.osmId === -1)?.fetchingAt).toBe(Date.now());
  // Trying again by hand while it's still down doesn't use up the queue's tries.
  vi.setSystemTime(Date.now() + 10_000);
  await expect(client.action(api.places.get, { osmId: 9 })).rejects.toThrow(/OSM returned 500/);
  expect((await rows(t)).find((r) => r.osmId === 9)).toMatchObject({ queuedAt: Date.now() + 50_000, attempts: 1 });
  down = false;
  vi.setSystemTime(Date.now() + 50_000);
  await t.action(internal.places.drain, {});
  const before = calls.length;
  expect((await client.action(api.places.get, { osmId: 9 })).url).toBeTruthy();
  expect(calls).toHaveLength(before);
});

test("a place OSM has no outline for isn't tried again, by hand or by the queue", async () => {
  vi.useFakeTimers();
  const { t, client } = await signedIn();
  // Nominatim's stub only knows relation 9.
  stubOSM(() => overpassAnswer);
  await expect(client.action(api.places.get, { osmId: 10 })).rejects.toThrow(/No boundary/);
  // Nor does warming queue it for a day, though failing by hand is all that's happened.
  await client.mutation(internal.places.enqueue, { osmIds: [10] });
  expect((await rows(t)).find((r) => r.osmId === 10)?.queuedAt).toBeUndefined();
  vi.setSystemTime(Date.now() + 25 * 60 * 60_000);
  await client.mutation(internal.places.enqueue, { osmIds: [10] });
  await t.action(internal.places.drain, {});
  const row = (await rows(t)).find((r) => r.osmId === 10);
  expect(row?.queuedAt).toBeUndefined();
  expect(row?.warmFailedAt).toBe(Date.now());
});

test("a copy already cached is still handed over when a refresh finds the place too big", async () => {
  vi.useFakeTimers();
  const { t, client } = await signedIn();
  const file = await t.run((ctx) => ctx.storage.store(new Blob(["old"])));
  await t.run((ctx) => ctx.db.insert("placeData", { osmId: 9, name: "Tiny", fetchedAt: Date.now() - expired, version: 2, file }));
  await client.mutation(internal.places.enqueue, { osmIds: [9] });
  const next = await t.mutation(internal.places.claimNext, {});
  if (next.kind !== "fetch") throw new Error("expected a fetch");
  await t.mutation(internal.places.finish, { osmId: 9, lease: next.lease, name: "Huge", tooBig: true });
  expect((await rows(t)).find((r) => r.osmId === 9)).toMatchObject({ file, tooBigAt: Date.now() });
  expect((await client.action(api.places.get, { osmId: 9 })).url).toBeTruthy();
  expect((await rows(t)).find((r) => r.osmId === 9)?.queuedAt).toBeUndefined();
});

test("someone adding a place the queue is already fetching waits for it", async () => {
  vi.useFakeTimers();
  const { t, client } = await signedIn();
  const calls = stubOSM(() => overpassAnswer);
  await client.mutation(internal.places.enqueue, { osmIds: [9] });
  const next = await t.mutation(internal.places.claimNext, {});
  if (next.kind !== "fetch") throw new Error("expected a fetch");
  const adding = client.action(api.places.get, { osmId: 9 });
  adding.catch(() => undefined);
  // The queue's download takes a minute and a half.
  for (let second = 0; second < 90; second++) await vi.advanceTimersByTimeAsync(1000);
  const file = await t.run((ctx) => ctx.storage.store(new Blob(["{}"])));
  await t.mutation(internal.places.finish, { osmId: 9, lease: next.lease, name: "Tiny", file });
  for (let second = 0; second < 3; second++) await vi.advanceTimersByTimeAsync(1000);
  expect((await adding).url).toBeTruthy();
  expect(calls).toEqual([]);
});

test("a secrets job failing on a queued place doesn't use up the queue's tries", async () => {
  vi.useFakeTimers();
  const { t } = await signedIn();
  const queuedAt = Date.now() + 60_000;
  await t.run((ctx) => ctx.db.insert("placeData", { osmId: 9, name: "", fetchedAt: 0, version: 2, queuedAt, attempts: 1 }));
  const claim = await t.mutation(internal.places.claim, { osmId: 9 });
  if (claim.kind !== "fetch") throw new Error("expected a fetch");
  await t.mutation(internal.places.finish, { osmId: 9, lease: claim.lease, by: "job" });
  const row = (await rows(t)).find((r) => r.osmId === 9);
  expect(row).toMatchObject({ queuedAt, attempts: 1 });
  expect(row?.fetchingAt).toBeUndefined();
});

async function people(...names: string[]) {
  const t = convexTest(schema, modules);
  const clients = [];
  for (const name of names) {
    const userId = await t.run((ctx) => ctx.db.insert("users", { name }));
    clients.push({ userId, client: t.withIdentity({ subject: userId }) });
  }
  return { t, clients };
}

/** Runs the worker's next `n` fetches, each a success, and says which places they were. */
async function serve(t: ReturnType<typeof convexTest>, n: number) {
  const order: number[] = [];
  while (order.length < n) {
    vi.setSystemTime(Date.now() + 1000);
    const next = await t.mutation(internal.places.claimNext, {});
    if (next.kind !== "fetch") return order;
    order.push(next.osmId);
    const file = await t.run((ctx) => ctx.storage.store(new Blob(["{}"])));
    await t.mutation(internal.places.finish, { osmId: next.osmId, lease: next.lease, name: "Done", file });
  }
  return order;
}

test("the queue takes turns between people, so one person's long list doesn't hold everyone else up", async () => {
  vi.useFakeTimers();
  const { t, clients: [hog, anna, ben] } = await people("Hog", "Anna", "Ben");
  await hog.client.mutation(internal.places.enqueue, { osmIds: Array.from({ length: 100 }, (_, i) => 1000 + i) });
  vi.setSystemTime(Date.now() + 10);
  await anna.client.mutation(internal.places.enqueue, { osmIds: [1, 2] });
  vi.setSystemTime(Date.now() + 10);
  await ben.client.mutation(internal.places.enqueue, { osmIds: [3] });
  expect(await serve(t, 7)).toEqual([1000, 1, 3, 1001, 2, 1002, 1003]);
  // Who asked is only kept while a place is on the queue, and only people still on it have a turn.
  expect((await rows(t)).filter((r) => r.queuedAt === undefined && r.queuedFor !== undefined)).toEqual([]);
  expect((await t.run((ctx) => ctx.db.query("placeTurns").collect())).map((turn) => turn.userId)).toEqual([hog.userId]);
});

test("queueing places one at a time doesn't get anyone extra turns", async () => {
  vi.useFakeTimers();
  const { t, clients: [hog, anna] } = await people("Hog", "Anna");
  await anna.client.mutation(internal.places.enqueue, { osmIds: [1, 2] });
  const order: number[] = [];
  for (const osmId of [100, 101, 102]) {
    vi.setSystemTime(Date.now() + 10);
    await hog.client.mutation(internal.places.enqueue, { osmIds: [osmId] });
    order.push(...await serve(t, 1));
  }
  expect(order).toEqual([1, 100, 2]);
});

test("places nobody in particular asked for, and ones queued before turns, still get theirs", async () => {
  vi.useFakeTimers();
  const { t, clients: [anna] } = await people("Anna");
  await t.run((ctx) => ctx.db.insert("placeData", { osmId: 50, name: "", fetchedAt: 0, version: 2, queuedAt: Date.now(), attempts: 0 }));
  await t.run((ctx) => ctx.db.insert("placeData", { osmId: 51, name: "", fetchedAt: 0, version: 2 }));
  // Queued by the old code: nobody has a turn yet.
  expect(await serve(t, 1)).toEqual([50]);
  await anna.client.mutation(internal.places.enqueue, { osmIds: [1, 2, 3] });
  vi.setSystemTime(Date.now() + 10);
  await t.mutation(internal.places.requeueMissing, {});
  expect((await serve(t, 4)).slice(0, 2)).toEqual([1, 51]);
});

test("a place queued before turns isn't left behind someone who keeps queueing", async () => {
  vi.useFakeTimers();
  const { t, clients: [hog] } = await people("Hog");
  await t.run((ctx) => ctx.db.insert("placeData", { osmId: 50, name: "", fetchedAt: 0, version: 2, queuedAt: Date.now(), attempts: 0 }));
  await hog.client.mutation(internal.places.enqueue, { osmIds: [1, 2, 3, 4] });
  expect(await serve(t, 3)).toContain(50);
});

test("someone back with a new list starts at the back, however long ago their last turn was", async () => {
  vi.useFakeTimers();
  const { t, clients: [hog, anna] } = await people("Hog", "Anna");
  await hog.client.mutation(internal.places.enqueue, { osmIds: [100] });
  expect(await serve(t, 1)).toEqual([100]);
  vi.setSystemTime(Date.now() + 1000);
  await anna.client.mutation(internal.places.enqueue, { osmIds: [1] });
  vi.setSystemTime(Date.now() + 1000);
  await hog.client.mutation(internal.places.enqueue, { osmIds: [101, 102] });
  expect(await serve(t, 3)).toEqual([1, 101, 102]);
});

test("opening a place someone else queued doesn't give you a turn on the queue", async () => {
  vi.useFakeTimers();
  const { t, clients: [hog, anna] } = await people("Hog", "Anna");
  await hog.client.mutation(internal.places.enqueue, { osmIds: [100] });
  const claim = await anna.client.mutation(internal.places.claim, { osmId: 100, person: true });
  if (claim.kind !== "fetch") throw new Error("expected a fetch");
  await t.mutation(internal.places.finish, { osmId: 100, lease: claim.lease, by: "person" });
  expect((await t.run((ctx) => ctx.db.query("placeTurns").collect())).map((turn) => turn.userId)).toEqual([hog.userId]);
});

test("background work gets a request in after a minute, however many places someone keeps opening", async () => {
  vi.useFakeTimers();
  const { t } = await signedIn();
  const take = (interactive: boolean, since = Date.now()) => t.mutation(internal.places.takeOverpass, { lease: Date.now(), interactive, since });
  const since = Date.now();
  expect(await take(true)).toBe(0);
  let lease = since;
  expect(await take(false, since)).toBeGreaterThan(0);
  vi.setSystemTime(since + 30_000);
  // Someone's waiting and the queue hasn't been for long: they go first.
  expect(await take(true)).toBe(500);
  await t.mutation(internal.places.releaseOverpass, { lease });
  expect(await take(false, since)).toBe(2000);
  lease = Date.now();
  expect(await take(true)).toBe(0);
  vi.setSystemTime(since + 61_000);
  // Now it has. They hold off for one request, then they're first again.
  expect(await take(true)).toBe(500);
  expect(await take(false, since)).toBe(2000);
  await t.mutation(internal.places.releaseOverpass, { lease });
  expect(await take(true)).toBe(500);
  lease = Date.now();
  expect(await take(false, since)).toBe(0);
  await t.mutation(internal.places.releaseOverpass, { lease });
  expect(await take(true)).toBe(0);
});

test("a deleted account's waiting opens stop rather than carry on unlimited", async () => {
  const { t, clients: [anna] } = await people("Anna");
  await t.run((ctx) => ctx.db.patch("users", anna.userId, { deletedAt: Date.now() }));
  await expect(anna.client.mutation(internal.places.claim, { osmId: 1, person: true })).rejects.toThrow(/Not signed in/);
});

test("a place refused for its size doesn't make the rest of the queue wait", async () => {
  vi.useFakeTimers();
  const { t, client } = await signedIn();
  const ring = [[110, -35], [130, -35], [130, -15], [110, -15], [110, -35]];
  vi.stubGlobal("fetch", async () => Response.json([{ osm_type: "relation", osm_id: 9, name: "Huge", geojson: { type: "Polygon", coordinates: [ring] } }]));
  await client.mutation(internal.places.enqueue, { osmIds: [9] });
  await t.action(internal.places.drain, {});
  const jobs = await t.run((ctx) => ctx.db.system.query("_scheduled_functions").collect());
  expect(jobs.filter((job) => job.name.includes("drain")).map((job) => job.scheduledTime)).toContain(Date.now() + 1100);
});

test("someone whose places are all waiting to be retried doesn't block the others", async () => {
  vi.useFakeTimers();
  const { t, clients: [hog, anna] } = await people("Hog", "Anna");
  await hog.client.mutation(internal.places.enqueue, { osmIds: [100] });
  const next = await t.mutation(internal.places.claimNext, {});
  if (next.kind !== "fetch") throw new Error("expected a fetch");
  await t.mutation(internal.places.finish, { osmId: 100, lease: next.lease });
  // Still theirs while it waits, so it's still their turn when it's due.
  expect((await rows(t)).find((r) => r.osmId === 100)?.queuedFor).toBe(hog.userId);
  await anna.client.mutation(internal.places.enqueue, { osmIds: [1] });
  expect(await serve(t, 1)).toEqual([1]);
});

test("one person can only have 1,000 places on the queue", async () => {
  vi.useFakeTimers();
  const { t, clients: [hog, anna] } = await people("Hog", "Anna");
  for (let start = 0; start < 1100; start += 100) {
    await hog.client.mutation(internal.places.enqueue, { osmIds: Array.from({ length: 100 }, (_, i) => 1000 + start + i) });
  }
  const queued = (await rows(t)).filter((r) => r.queuedAt !== undefined);
  expect(queued).toHaveLength(1000);
  // Nor by opening ones that have expired, or that fail.
  const file = await t.run((ctx) => ctx.storage.store(new Blob(["old"])));
  await t.run((ctx) => ctx.db.insert("placeData", { osmId: 6000, name: "", fetchedAt: Date.now() - expired, version: 2, file }));
  expect((await hog.client.mutation(internal.places.claim, { osmId: 6000, person: true })).kind).toBe("ready");
  const failing = await hog.client.mutation(internal.places.claim, { osmId: 6001, person: true });
  if (failing.kind !== "fetch") throw new Error("expected a fetch");
  await t.mutation(internal.places.finish, { osmId: 6001, lease: failing.lease, by: "person" });
  expect((await rows(t)).filter((r) => r.osmId >= 6000 && r.queuedAt !== undefined)).toEqual([]);
  await anna.client.mutation(internal.places.enqueue, { osmIds: [1] });
  expect((await rows(t)).find((r) => r.osmId === 1)?.queuedAt).toBeDefined();
  // As theirs are fetched, there's room for more.
  await serve(t, 3);
  await hog.client.mutation(internal.places.enqueue, { osmIds: [5000] });
  expect((await rows(t)).find((r) => r.osmId === 5000)?.queuedAt).toBeDefined();
});

test("one person can only be fetching three places at once by opening them", async () => {
  vi.useFakeTimers();
  const { t, clients: [hog, anna] } = await people("Hog", "Anna");
  const claims = [];
  for (const osmId of [1, 2, 3]) claims.push(await hog.client.mutation(internal.places.claim, { osmId, person: true }));
  expect(claims.map((c) => c.kind)).toEqual(["fetch", "fetch", "fetch"]);
  expect(await hog.client.mutation(internal.places.claim, { osmId: 4, person: true })).toEqual({ kind: "busy" });
  expect(await anna.client.mutation(internal.places.claim, { osmId: 4, person: true })).toMatchObject({ kind: "fetch" });
  // One of theirs finishing, or its action dying, makes room.
  const [first] = claims;
  if (first.kind !== "fetch") throw new Error("expected a fetch");
  await t.mutation(internal.places.finish, { osmId: 1, lease: first.lease, by: "person" });
  expect((await rows(t)).find((r) => r.osmId === 1)).toMatchObject({ queuedFor: hog.userId });
  expect((await rows(t)).find((r) => r.osmId === 1)?.fetchingFor).toBeUndefined();
  expect(await hog.client.mutation(internal.places.claim, { osmId: 5, person: true })).toMatchObject({ kind: "fetch" });
  expect(await hog.client.mutation(internal.places.claim, { osmId: 6, person: true })).toEqual({ kind: "busy" });
  vi.setSystemTime(Date.now() + 10 * 60 * 1000);
  expect(await hog.client.mutation(internal.places.claim, { osmId: 6, person: true })).toMatchObject({ kind: "fetch" });
});

test("a place that can't work doesn't make the rest of the queue wait", async () => {
  vi.useFakeTimers();
  const { t, client } = await signedIn();
  // Nominatim's stub only knows relation 9.
  stubOSM(() => overpassAnswer);
  await client.mutation(internal.places.enqueue, { osmIds: [10] });
  await t.action(internal.places.drain, {});
  const jobs = await t.run((ctx) => ctx.db.system.query("_scheduled_functions").collect());
  expect(jobs.filter((job) => job.name.includes("drain")).map((job) => job.scheduledTime)).toContain(Date.now() + 1100);
});

test("deleting an account forgets which places it asked for, and leaves them queued", async () => {
  vi.useFakeTimers();
  const { t, clients: [anna, ben] } = await people("Anna", "Ben");
  await anna.client.mutation(internal.places.enqueue, { osmIds: [1, 2] });
  await anna.client.mutation(internal.places.claim, { osmId: 3, person: true });
  await ben.client.mutation(internal.places.enqueue, { osmIds: [4] });
  expect(await t.mutation(internal.places.forgetRequester, { userId: anna.userId, limit: 2 })).toBe(2);
  expect(await t.mutation(internal.places.forgetRequester, { userId: anna.userId, limit: 2 })).toBe(1);
  expect(await t.mutation(internal.places.forgetRequester, { userId: anna.userId, limit: 2 })).toBe(0);
  const all = await rows(t);
  expect(all.filter((r) => r.queuedFor === anna.userId || r.fetchingFor === anna.userId)).toEqual([]);
  expect(all.find((r) => r.osmId === 4)?.queuedFor).toBe(ben.userId);
  expect((await serve(t, 3)).sort()).toEqual([1, 2, 4]);
});

test("the worker takes a breather after a failure, so a long queue doesn't hammer Overpass while it's down", async () => {
  vi.useFakeTimers();
  const { t, client } = await signedIn();
  stubOSM(() => undefined);
  await client.mutation(internal.places.enqueue, { osmIds: [9] });
  await t.action(internal.places.drain, {});
  const jobs = await t.run((ctx) => ctx.db.system.query("_scheduled_functions").collect());
  expect(jobs.filter((job) => job.name.includes("drain")).map((job) => job.scheduledTime)).toContain(Date.now() + 30_000);
});

test("a place with too many streets to cache isn't downloaded again and again", async () => {
  vi.useFakeTimers();
  const { t, client } = await signedIn();
  await client.mutation(internal.places.enqueue, { osmIds: [9] });
  const next = await t.mutation(internal.places.claimNext, {});
  if (next.kind !== "fetch") throw new Error("expected a fetch");
  await t.mutation(internal.places.finish, { osmId: 9, lease: next.lease, permanent: true });
  expect((await rows(t)).find((r) => r.osmId === 9)).toMatchObject({ warmFailedAt: Date.now() });
  expect(await t.mutation(internal.places.claimNext, {})).toEqual({ kind: "done" });
});

test("the worker carries on after a place's street fetch fails", async () => {
  vi.useFakeTimers();
  const { t, client } = await signedIn();
  stubOSM(() => undefined);
  await client.mutation(internal.places.enqueue, { osmIds: [9] });
  await t.action(internal.places.drain, {});
  const row = (await rows(t)).find((r) => r.osmId === 9);
  expect(row).toMatchObject({ queuedAt: Date.now() + 60_000, attempts: 1 });
  expect(row?.fetchingAt).toBeUndefined();
  const scheduled = await t.run((ctx) => ctx.db.system.query("_scheduled_functions").collect());
  expect(scheduled.filter((s) => s.name.includes("drain") && s.state.kind === "pending").length).toBeGreaterThan(0);
});

test("a place whose fetch died with the worker stays queued, and each death counts as a try", async () => {
  vi.useFakeTimers();
  const { t, client } = await signedIn();
  await client.mutation(internal.places.enqueue, { osmIds: [9] });
  // Eight tries, like a fetch that fails cleanly, and finish() never runs for any of them.
  for (let attempt = 0; attempt < 8; attempt++) {
    expect(await t.mutation(internal.places.claimNext, {})).toMatchObject({ kind: "fetch", osmId: 9 });
    expect((await rows(t)).find((r) => r.osmId === 9)?.attempts).toBe(attempt);
    // Not handed out again while the dead fetch's lease could still be live. The worker
    // looks again every minute meanwhile, for anything else queued since.
    expect(await t.mutation(internal.places.claimNext, {})).toEqual({ kind: "wait", ms: 60_000 });
    vi.setSystemTime(Date.now() + 10 * 60 * 1000);
  }
  expect(await t.mutation(internal.places.claimNext, {})).toEqual({ kind: "skip" });
  expect(await t.mutation(internal.places.claimNext, {})).toEqual({ kind: "done" });
  const row = (await rows(t)).find((r) => r.osmId === 9);
  expect([row?.queuedAt, row?.attempts, row?.fetchingAt]).toEqual([undefined, undefined, undefined]);
});

test("a worker that died is started again while places are still queued", async () => {
  vi.useFakeTimers();
  const { t, client } = await signedIn();
  const worker = async () => (await rows(t)).find((r) => r.osmId === -1);
  // Nothing queued: nothing to start.
  await t.mutation(internal.places.resumeWorker, {});
  expect(await worker()).toBeUndefined();
  await client.mutation(internal.places.enqueue, { osmIds: [9] });
  await t.mutation(internal.places.claimNext, {});
  const heartbeat = (await worker())?.fetchingAt;
  // Still within its lease, it might be running, so it's left alone.
  vi.setSystemTime(Date.now() + 60_000);
  await t.mutation(internal.places.resumeWorker, {});
  expect((await worker())?.fetchingAt).toBe(heartbeat);
  vi.setSystemTime(Date.now() + 10 * 60 * 1000);
  await t.mutation(internal.places.resumeWorker, {});
  expect((await worker())?.fetchingAt).toBe(Date.now());
});

test("a place the old worker dropped mid-fetch goes back on the queue with requeueMissing", async () => {
  vi.useFakeTimers();
  const { t } = await signedIn();
  // What the previous code left when its worker ran out of memory: off the queue, still marked as fetching.
  await t.run((ctx) => ctx.db.insert("placeData", { osmId: 9, name: "", fetchedAt: 0, version: 2, fetchingAt: Date.now(), attempts: 0 }));
  vi.setSystemTime(Date.now() + 10 * 60 * 1000);
  expect(await t.mutation(internal.places.requeueMissing, {})).toEqual({ queued: 1 });
  expect(await t.mutation(internal.places.claimNext, {})).toMatchObject({ kind: "fetch", osmId: 9 });
  // The fetch that died counts as one of its tries.
  expect((await rows(t)).find((r) => r.osmId === 9)?.attempts).toBe(1);
});

test("a suburb too heavy for one Overpass query is fetched in quarters and stored as one file", async () => {
  const { t } = await signedIn();
  const queries: string[] = [];
  stubOSM((_, query) => {
    queries.push(query);
    // The whole suburb times out at Overpass's gateway (WALKIES-8); its quarters don't.
    if (queries.length === 1) return 504;
    const [south, west] = query.match(/\((-?[\d.]+),(-?[\d.]+),/)!.slice(1).map(Number);
    return { elements: [{ type: "way", id: queries.length, tags: { highway: "footway" }, geometry: [{ lat: south, lon: west }, { lat: south + 0.001, lon: west + 0.001 }] }] };
  });
  const boundary = [[[[115, -33], [115.01, -33], [115.01, -33.01], [115, -33]]]];
  const file = await t.action(internal.placeStreets.download, { boundary: JSON.stringify(boundary), deadline: Date.now() + 9 * 60 * 1000 });
  const stored = await t.run(async (ctx) => JSON.parse(await (await ctx.storage.get(file))!.text()));
  expect(queries).toHaveLength(5);
  const box = (query: string) => query.match(/\(([-\d.,]+)\);/)![1];
  expect(box(queries[0])).toBe("-33.01,115,-33,115.01");
  expect(queries.slice(1).map(box).sort()).toEqual([
    "-33.005,115,-33,115.005", "-33.005,115.005,-33,115.01", "-33.01,115,-33.005,115.005", "-33.01,115.005,-33.005,115.01",
  ].sort());
  expect(stored.boundary).toEqual(boundary);
  expect(stored.ways).toHaveLength(4);
});

const square = [[[[115, -33], [115.01, -33], [115.01, -33.01], [115, -33]]]];
const footway = (id: number, query: string) => {
  const [south, west] = query.match(/\((-?[\d.]+),(-?[\d.]+),/)!.slice(1).map(Number);
  return { elements: [{ type: "way", id, tags: { highway: "footway" }, geometry: [{ lat: south, lon: west }, { lat: south + 0.001, lon: west + 0.001 }] }] };
};

test("a server stuck on 504s is passed over for the other one", async () => {
  const { t } = await signedIn();
  const asked: string[] = [];
  stubOSM((url, query) => {
    asked.push(new URL(url).host);
    return url.includes("overpass-api.de") ? 504 : footway(asked.length, query);
  });
  const file = await t.action(internal.placeStreets.download, { boundary: JSON.stringify(square), deadline: Date.now() + 9 * 60 * 1000 });
  const stored = await t.run(async (ctx) => JSON.parse(await (await ctx.storage.get(file))!.text()));
  // The first 504 splits the suburb, and every quarter goes to the server that's answering.
  expect(asked).toEqual(["overpass-api.de", "maps.mail.ru", "maps.mail.ru", "maps.mail.ru", "maps.mail.ru"]);
  expect(stored.ways).toHaveLength(4);
});

test("a broken answer from one server means asking the other", async () => {
  const { t } = await signedIn();
  stubOSM((url, query) => url.includes("overpass-api.de") ? {} : footway(1, query));
  const file = await t.action(internal.placeStreets.download, { boundary: JSON.stringify(square), deadline: Date.now() + 9 * 60 * 1000 });
  const stored = await t.run(async (ctx) => JSON.parse(await (await ctx.storage.get(file))!.text()));
  expect(stored.ways).toHaveLength(1);
});

test("no Overpass request starts once the caller's time is nearly up", async () => {
  const { t } = await signedIn();
  const calls = stubOSM(() => ({ elements: [] }));
  await expect(t.action(internal.placeStreets.download, { boundary: JSON.stringify(square), deadline: Date.now() + 25_000 })).rejects.toThrow(/Ran out of time/);
  expect(calls).toHaveLength(0);
});

test("Overpass saying it timed out, or our own timeout firing, splits the box too", async () => {
  const { t } = await signedIn();
  let n = 0;
  vi.stubGlobal("fetch", async (input: string | URL, init?: RequestInit) => {
    if (String(input).includes("nominatim")) throw new Error("not used");
    n++;
    if (n === 1) return Response.json({ remark: "runtime error: timeout", elements: [] });
    if (n === 2) throw Object.assign(new Error("The operation was aborted"), { name: "AbortError" });
    return Response.json(footway(n, new URLSearchParams(String(init?.body)).get("data")!));
  });
  const file = await t.action(internal.placeStreets.download, { boundary: JSON.stringify(square), deadline: Date.now() + 9 * 60 * 1000 });
  const stored = await t.run(async (ctx) => JSON.parse(await (await ctx.storage.get(file))!.text()));
  // The whole box timed out, then its first quarter did, so that quarter came in four.
  expect(n).toBe(1 + 1 + 4 + 3);
  expect(stored.ways).toHaveLength(7);
});

test("a bad way from one server means asking the other, and a stuck server is passed over", async () => {
  const { t } = await signedIn();
  const asked: string[] = [];
  vi.stubGlobal("fetch", async (input: string | URL, init?: RequestInit) => {
    asked.push(new URL(String(input)).host);
    const query = new URLSearchParams(String(init?.body)).get("data")!;
    if (asked.length === 1) return Response.json({ elements: [{ type: "way", id: 1, tags: { highway: "footway" }, geometry: [{ lat: null, lon: 115 }] }] });
    if (asked.length === 2) throw Object.assign(new Error("The operation was aborted"), { name: "AbortError" });
    return Response.json(footway(asked.length, query));
  });
  await t.action(internal.placeStreets.download, { boundary: JSON.stringify(square), deadline: Date.now() + 9 * 60 * 1000 });
  // The bad answer sent it to the other server, which got stuck, so the box was split
  // and its quarters went back to the first.
  expect(asked).toEqual(["overpass-api.de", "maps.mail.ru", "overpass-api.de", "overpass-api.de", "overpass-api.de", "overpass-api.de"]);
});

// Nominatim's answer for a place the size of a state (about 1,000 km by 1,000 km).
function stubHugePlace() {
  const calls: string[] = [];
  vi.stubGlobal("fetch", async (input: string | URL) => {
    const url = String(input);
    calls.push(url);
    if (!url.includes("nominatim")) throw new Error("Overpass shouldn't be asked");
    const ring = [[115, -35], [125, -35], [125, -25], [115, -25], [115, -35]];
    return Response.json([{ osm_type: "relation", osm_id: 80500, name: "Australia", geojson: { type: "Polygon", coordinates: [ring] } }]);
  });
  return calls;
}

test("a place far too big to walk round (a state, a country) is refused before Overpass is asked", async () => {
  vi.useFakeTimers();
  const { t, client } = await signedIn();
  const calls = stubHugePlace();
  await expect(client.action(api.places.get, { osmId: 80500 })).rejects.toThrow(/too big/);
  expect(calls.every((url) => url.includes("nominatim"))).toBe(true);
  const row = (await rows(t)).find((r) => r.osmId === 80500);
  expect(row?.fetchingAt).toBeUndefined();
});

test("the warm queue drops a place that's far too big rather than retrying it", async () => {
  vi.useFakeTimers();
  const { t, client } = await signedIn();
  stubHugePlace();
  await client.mutation(internal.places.enqueue, { osmIds: [80500] });
  await t.action(internal.places.drain, {});
  const row = (await rows(t)).find((r) => r.osmId === 80500);
  expect([row?.queuedAt, row?.attempts, row?.fetchingAt]).toEqual([undefined, undefined, undefined]);
});

test("a request cut short by the deadline says it ran out of time instead of splitting", async () => {
  const { t } = await signedIn();
  let n = 0;
  vi.stubGlobal("fetch", async () => { n++; throw Object.assign(new Error("This operation was aborted"), { name: "AbortError" }); });
  // 60 s left: past the 20 s kept for saving, so the request's timeout is cut below 135 s.
  await expect(t.action(internal.placeStreets.download, { boundary: JSON.stringify(square), deadline: Date.now() + 60_000 })).rejects.toThrow(/Ran out of time/);
  expect(n).toBe(1);
});

test("a refused place stays refused: warming it again, or opening it, doesn't look it up again", async () => {
  vi.useFakeTimers();
  const { t, client } = await signedIn();
  const calls = stubHugePlace();
  await expect(client.action(api.places.get, { osmId: 80500 })).rejects.toThrow(/too big/);
  const lookups = calls.length;
  await client.mutation(internal.places.enqueue, { osmIds: [80500] });
  expect((await rows(t)).find((r) => r.osmId === 80500)?.queuedAt).toBeUndefined();
  expect(await t.mutation(internal.places.requeueMissing, {})).toEqual({ queued: 0 });
  await expect(client.action(api.places.get, { osmId: 80500 })).rejects.toThrow(/too big/);
  expect(calls).toHaveLength(lookups);
});

test("tiny islands far apart are refused too: it's the box Overpass is asked about that counts", async () => {
  vi.useFakeTimers();
  const { client } = await signedIn();
  vi.stubGlobal("fetch", async (input: string | URL) => {
    if (!String(input).includes("nominatim")) throw new Error("Overpass shouldn't be asked");
    const square = (lon: number, lat: number) => [[[lon, lat], [lon + 0.01, lat], [lon + 0.01, lat + 0.01], [lon, lat + 0.01], [lon, lat]]];
    return Response.json([{ osm_type: "relation", osm_id: 77, name: "Scattered", geojson: { type: "MultiPolygon", coordinates: [square(115, -35), square(125, -25)] } }]);
  });
  await expect(client.action(api.places.get, { osmId: 77 })).rejects.toThrow(/too big/);
});
