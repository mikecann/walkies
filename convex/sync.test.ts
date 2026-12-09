/// <reference types="vite/client" />
import { convexTest } from "convex-test";
import { expect, test } from "vitest";
import { api, internal } from "./_generated/api";
import schema from "./schema";

const ledger = JSON.stringify({ purchases: [], claims: [], spyglasses: [], equipped: {
  marker: "marker.dot", trail: "trail.teal", clouds: "clouds.classic", cover: "cover.red",
  celebration: "celebration.confetti", updatedAt: 0,
} });
const modules = import.meta.glob(["./**/*.{ts,js}", "!./**/*.test.ts"]);

test("old clients cannot restore local-grid places, walks, secrets or ledgers", async () => {
  const t = convexTest(schema, modules);
  const userId = await t.run((ctx) => ctx.db.insert("users", { name: "Mike" }));
  const client = t.withIdentity({ subject: userId });
  const file = await t.run((ctx) => ctx.storage.store(new Blob(["raw GPS"])));
  const calls = [
    [api.sync.savePlace, { clientId: "place", name: "Home", createdAt: 1, updatedAt: 1, file }],
    [api.sync.deletePlace, { clientId: "place" }],
    [api.sync.saveWalk, { clientId: "walk", startedAt: 1, endedAt: 2, distance: 10, newTiles: 1, file }],
    [api.sync.saveSecrets, { secrets: [{ secretId: "secret", foundAt: 1 }] }],
    [api.sync.saveProgress, { ledger }],
  ] as const;
  for (const [fn, args] of calls) {
    // These deliberately bypass the TS contract to exercise runtime validation.
    await expect(client.mutation(fn, args as never)).rejects.toThrow();
    await expect(client.mutation(fn, { ...args, gridVersion: 1 } as never)).rejects.toThrow();
  }
  expect((await client.query(api.sync.snapshot, {})).places).toEqual([]);
  await client.mutation(api.sync.savePlace, { ...calls[0][1], gridVersion: 2 });
  await client.mutation(api.sync.saveSecrets, { secrets: [...calls[3][1].secrets], gridVersion: 2 });
  await client.mutation(api.sync.saveProgress, { ledger, gridVersion: 2 });
  const snapshot = await client.query(api.sync.snapshot, {});
  expect(snapshot.places).toHaveLength(1);
  expect(snapshot.secrets).toHaveLength(1);
  expect(snapshot.progress).not.toBeNull();
});

test("world clients replace old walk blobs while keeping the walk identity and raw GPS", async () => {
  const t = convexTest(schema, modules);
  const userId = await t.run((ctx) => ctx.db.insert("users", { name: "Mike" }));
  const client = t.withIdentity({ subject: userId });
  const oldFile = await t.run((ctx) => ctx.storage.store(new Blob(["old coverage, same GPS"])));
  await t.run((ctx) => ctx.db.insert("walks", {
    userId, clientId: "walk", startedAt: 1, endedAt: 2, distance: 10, newTiles: 99, file: oldFile,
  }));
  const file = await t.run((ctx) => ctx.storage.store(new Blob(["world coverage, same GPS"])));
  await client.mutation(api.sync.saveWalk, {
    gridVersion: 2, clientId: "walk", startedAt: 1, endedAt: 2, distance: 10, newTiles: 2, file,
  });
  const rows = await t.run((ctx) => ctx.db.query("walks").collect());
  expect(rows).toHaveLength(1);
  expect(rows[0]).toMatchObject({ clientId: "walk", newTiles: 2, file });
  expect(await t.run((ctx) => ctx.storage.get(oldFile))).toBeNull();
});

test("walk links can be left out of the snapshot and asked for just for missing walks", async () => {
  const t = convexTest(schema, modules);
  const userId = await t.run((ctx) => ctx.db.insert("users", { name: "Mike" }));
  const client = t.withIdentity({ subject: userId });
  const otherId = await t.run((ctx) => ctx.db.insert("users", { name: "Seth" }));
  // Each walk its own upload, as the phones do it.
  const upload = () => t.run((ctx) => ctx.storage.store(new Blob(["raw GPS"])));
  for (const clientId of ["a", "b"]) {
    await client.mutation(api.sync.saveWalk, { clientId, startedAt: 1, endedAt: 2, distance: 10, newTiles: 1, file: await upload(), gridVersion: 2 });
  }
  await t.withIdentity({ subject: otherId }).mutation(api.sync.saveWalk, { clientId: "theirs", startedAt: 1, endedAt: 2, distance: 10, newTiles: 1, file: await upload(), gridVersion: 2 });
  // Older phones still get every link.
  expect((await client.query(api.sync.snapshot, {})).walks.every((w) => w.url !== null)).toBe(true);
  const lean = await client.query(api.sync.snapshot, { walkUrls: false });
  expect(lean.walks.map((w) => [w.clientId, w.url]).sort()).toEqual([["a", null], ["b", null]]);
  const links = await client.query(api.sync.walkUrls, { clientIds: ["b", "b", "theirs", "nope"] });
  expect(links.map((w) => w.clientId)).toEqual(["b"]);
  expect(links[0].url).toBeTruthy();
});

test("a save can't take over a file something else uses, so it can't be deleted", async () => {
  const t = convexTest(schema, modules);
  const userId = await t.run((ctx) => ctx.db.insert("users", { name: "Guest", guest: true }));
  const client = t.withIdentity({ subject: userId });
  // A shared street file, as places:get hands out, and someone else's walk.
  const streets = await t.run((ctx) => ctx.storage.store(new Blob(["streets"])));
  await t.run((ctx) => ctx.db.insert("placeData", { osmId: 1, name: "Fremantle", fetchedAt: 1, version: 2, file: streets }));
  const otherId = await t.run((ctx) => ctx.db.insert("users", { name: "Other" }));
  const theirs = await t.run((ctx) => ctx.storage.store(new Blob(["their GPS"])));
  await t.run((ctx) => ctx.db.insert("walks", { userId: otherId, clientId: "w", startedAt: 1, endedAt: 2, distance: 1, newTiles: 0, file: theirs }));
  for (const file of [streets, theirs]) {
    const place = { gridVersion: 2 as const, clientId: "p", name: "Mine", createdAt: 1, updatedAt: 1, file };
    await expect(client.mutation(api.sync.savePlace, place)).rejects.toThrow("already in use");
    await expect(client.mutation(api.sync.saveWalk, { gridVersion: 2, clientId: "w", startedAt: 1, endedAt: 2, distance: 1, newTiles: 0, file })).rejects.toThrow("already in use");
  }
  // Its own fresh upload is fine, and saving the same file again doesn't delete it.
  const mine = await t.run((ctx) => ctx.storage.store(new Blob(["my place"])));
  const place = { gridVersion: 2 as const, clientId: "p", name: "Mine", createdAt: 1, updatedAt: 1, file: mine };
  await client.mutation(api.sync.savePlace, place);
  await client.mutation(api.sync.savePlace, place);
  await client.mutation(api.sync.savePlace, { ...place, updatedAt: 2 });
  expect(await t.run((ctx) => ctx.storage.getUrl(mine))).not.toBeNull();
  expect(await t.run((ctx) => ctx.storage.getUrl(streets))).not.toBeNull();
  expect(await t.run((ctx) => ctx.storage.getUrl(theirs))).not.toBeNull();
});

test("steps that arrive after a walk went up reach the snapshot for other phones", async () => {
  const t = convexTest(schema, modules);
  const userId = await t.run((ctx) => ctx.db.insert("users", { name: "Mike" }));
  const client = t.withIdentity({ subject: userId });
  const upload = () => t.run((ctx) => ctx.storage.store(new Blob(["raw GPS"])));
  const walk = { gridVersion: 2 as const, clientId: "walk", startedAt: 1, endedAt: 2, distance: 10, newTiles: 1 };
  await client.mutation(api.sync.saveWalk, { ...walk, file: await upload() });
  expect((await client.query(api.sync.snapshot, { walkUrls: false })).walks).toEqual([{ clientId: "walk", url: null }]);
  await client.mutation(api.sync.saveWalk, { ...walk, steps: 1234, file: await upload() });
  expect((await client.query(api.sync.snapshot, { walkUrls: false })).walks).toEqual([{ clientId: "walk", url: null, steps: 1234 }]);
});

test("a later save without steps keeps the steps already on the walk", async () => {
  const t = convexTest(schema, modules);
  const userId = await t.run((ctx) => ctx.db.insert("users", { name: "Mike" }));
  const client = t.withIdentity({ subject: userId });
  const upload = () => t.run((ctx) => ctx.storage.store(new Blob(["raw GPS"])));
  const walk = { gridVersion: 2 as const, clientId: "walk", startedAt: 1, endedAt: 2, distance: 10, newTiles: 1 };
  await client.mutation(api.sync.saveWalk, { ...walk, steps: 1234, file: await upload() });
  // New credit for a place added later goes up again, without a step count of its own.
  await client.mutation(api.sync.saveWalk, { ...walk, newTiles: 3, file: await upload() });
  const [row] = await t.run((ctx) => ctx.db.query("walks").collect());
  expect(row).toMatchObject({ newTiles: 3, steps: 1234 });
});

test("an older copy of a walk that ends earlier never replaces the whole walk", async () => {
  // A phone restored from a backup taken mid-walk closes that walk at its last restored
  // fix and sends it up, though the account already has all of it.
  const t = convexTest(schema, modules);
  const userId = await t.run((ctx) => ctx.db.insert("users", { name: "Mike" }));
  const client = t.withIdentity({ subject: userId });
  const full = await t.run((ctx) => ctx.storage.store(new Blob(["the whole walk"])));
  const walk = { gridVersion: 2 as const, clientId: "walk", startedAt: 1, newTiles: 3 };
  await client.mutation(api.sync.saveWalk, { ...walk, endedAt: 2000, distance: 800, steps: 1200, file: full });
  const cut = await t.run((ctx) => ctx.storage.store(new Blob(["the first half"])));
  await client.mutation(api.sync.saveWalk, { ...walk, endedAt: 1500, distance: 400, newTiles: 1, file: cut });
  const rows = await t.run((ctx) => ctx.db.query("walks").collect());
  expect(rows).toHaveLength(1);
  expect(rows[0]).toMatchObject({ endedAt: 2000, distance: 800, newTiles: 3, steps: 1200, file: full });
  expect(await t.run((ctx) => ctx.storage.getUrl(full))).not.toBeNull();
  // Nothing points at the short copy, so it isn't kept.
  expect(await t.run((ctx) => ctx.storage.getUrl(cut))).toBeNull();
  // The same walk ending later, or at the same time, still replaces it as before.
  const again = await t.run((ctx) => ctx.storage.store(new Blob(["the whole walk, new credit"])));
  await client.mutation(api.sync.saveWalk, { ...walk, endedAt: 2000, distance: 800, newTiles: 4, file: again });
  expect((await t.run((ctx) => ctx.db.query("walks").collect()))[0]).toMatchObject({ newTiles: 4, steps: 1200, file: again });
  expect(await t.run((ctx) => ctx.storage.getUrl(full))).toBeNull();
});

test("a deleted place stays deleted when another phone's copy goes up, but can be added again", async () => {
  const t = convexTest(schema, modules);
  const userId = await t.run((ctx) => ctx.db.insert("users", { name: "Mike" }));
  const client = t.withIdentity({ subject: userId });
  const upload = () => t.run((ctx) => ctx.storage.store(new Blob(["city"])));
  const place = { gridVersion: 2 as const, clientId: "suburb", name: "Fremantle", createdAt: 100, updatedAt: 100 };
  const snapshot = () => client.query(api.sync.snapshot, {});
  expect(await client.mutation(api.sync.savePlace, { ...place, adopt: true, file: await upload() })).toBe(0);
  await client.mutation(api.sync.deletePlace, { gridVersion: 2, clientId: "suburb", generation: 0 });
  expect((await snapshot()).deletedPlaces).toEqual([{ clientId: "suburb", generation: 0 }]);

  // The other phone walked there since, so its copy is newer, but it's of the deleted generation.
  // Its clock doesn't matter: nothing here compares phone clocks.
  const stale = await upload();
  await client.mutation(api.sync.savePlace, { ...place, createdAt: 9e12, updatedAt: 9e12, generation: 0, file: stale });
  expect((await snapshot()).places).toEqual([]);
  expect(await t.run((ctx) => ctx.storage.get(stale))).toBeNull();
  // An older version that sends no generation is the first one.
  await client.mutation(api.sync.savePlace, { ...place, updatedAt: 9e12, file: await upload() });
  expect((await snapshot()).places).toEqual([]);

  // Added again: the next generation, whatever the phone's clock says.
  expect(await client.mutation(api.sync.savePlace, { ...place, createdAt: 1, updatedAt: 1, adopt: true, file: await upload() })).toBe(1);
  expect((await snapshot()).places.map((p) => [p.clientId, p.generation])).toEqual([["suburb", 1]]);
  // A second phone adding it too joins that generation rather than starting another.
  expect(await client.mutation(api.sync.savePlace, { ...place, updatedAt: 2, adopt: true, file: await upload() })).toBe(1);
  // A pre-delete copy that turns up after the re-add still can't replace it.
  await client.mutation(api.sync.savePlace, { ...place, updatedAt: 9e13, generation: 0, file: await upload() });
  expect((await snapshot()).places[0].updatedAt).toBe(2);

  // A phone that added it before hearing of a later delete stays deleted.
  await client.mutation(api.sync.deletePlace, { gridVersion: 2, clientId: "other", generation: 0 });
  expect(await client.mutation(api.sync.savePlace, { ...place, clientId: "other", adopt: true, after: -1, file: await upload() })).toBeNull();
  expect(await client.mutation(api.sync.savePlace, { ...place, clientId: "other", adopt: true, after: 0, file: await upload() })).toBe(1);

  // Nor can it take over once the place has been added again since.
  expect(await client.mutation(api.sync.savePlace, { ...place, clientId: "other", updatedAt: 9e13, adopt: true, after: -1, file: await upload() })).toBeNull();
  expect((await snapshot()).places.find((p) => p.clientId === "other")?.updatedAt).toBe(100);

  // A phone that deleted the first generation offline syncs late: the re-add stays.
  await client.mutation(api.sync.deletePlace, { gridVersion: 2, clientId: "suburb", generation: 0 });
  expect((await snapshot()).places.map((p) => [p.clientId, p.generation])).toEqual([["other", 1], ["suburb", 1]]);
  // An older version's delete takes whatever's there.
  await client.mutation(api.sync.deletePlace, { gridVersion: 2, clientId: "suburb" });
  expect(await snapshot()).toMatchObject({ places: [{ clientId: "other" }], deletedPlaces: [{ clientId: "other" }, { clientId: "suburb", generation: 1 }] });
});

test("merging duplicate accounts keeps deletions, the newest generation and every live place", async () => {
  const t = convexTest(schema, modules);
  const [keep, gone] = await t.run(async (ctx) => [
    await ctx.db.insert("users", { name: "Mike", email: "m@example.com", emailVerified: true }),
    await ctx.db.insert("users", { name: "Mike", email: "m@example.com", emailVerified: true }),
  ]);
  const upload = () => t.run((ctx) => ctx.storage.store(new Blob(["city"])));
  const place = { gridVersion: 2 as const, name: "Fremantle", createdAt: 100, updatedAt: 100 };
  const a = t.withIdentity({ subject: keep }), b = t.withIdentity({ subject: gone });
  // Deleted in one account, still there in the other.
  await a.mutation(api.sync.savePlace, { ...place, clientId: "deleted", adopt: true, file: await upload() });
  await a.mutation(api.sync.deletePlace, { gridVersion: 2, clientId: "deleted", generation: 0 });
  await b.mutation(api.sync.savePlace, { ...place, clientId: "deleted", updatedAt: 500, generation: 0, file: await upload() });
  // Added again in one, a newer copy in the other: the newer copy wins, numbered past both.
  await a.mutation(api.sync.savePlace, { ...place, clientId: "again", adopt: true, file: await upload() });
  await a.mutation(api.sync.deletePlace, { gridVersion: 2, clientId: "again", generation: 0 });
  await a.mutation(api.sync.savePlace, { ...place, clientId: "again", adopt: true, file: await upload() });
  await b.mutation(api.sync.savePlace, { ...place, clientId: "again", updatedAt: 900, generation: 0, file: await upload() });
  expect(await t.mutation(internal.users.mergeDuplicateUsers, {})).toEqual({ merged: 1 });
  const rows = await t.run(async (ctx) => ({
    places: await ctx.db.query("places").collect(),
    deletions: await ctx.db.query("deletedPlaces").collect(),
  }));
  // Each account numbered its own generations, so a place live in either stays, past the deletion.
  expect(rows.places.map((p) => [p.clientId, p.generation, p.updatedAt]).sort()).toEqual([["again", 1, 900], ["deleted", 1, 500]]);
  expect(rows.deletions.map((d) => [d.clientId, d.generation]).sort()).toEqual([["again", 0], ["deleted", 0]]);
  expect(new Set([...rows.places, ...rows.deletions].map((r) => r.userId)).size).toBe(1);
});
