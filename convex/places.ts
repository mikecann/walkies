import { ConvexError, v, type Infer } from "convex/values";
import { action, internalAction, internalMutation, internalQuery, type ActionCtx, type MutationCtx } from "./_generated/server";
import { internal } from "./_generated/api";
import type { Doc, Id } from "./_generated/dataModel";
import { currentUserId } from "./users";
import { fetchJSON } from "./osm";
import { boundaryArea } from "./loreChecks";
import { boundaryBox, boundaryFromNominatim, boxArea } from "./placeData";

// The street cache's format and filtering. Bump it when either changes: rows with an
// older version are fetched again when someone opens the place, and
// `requeueMissing` puts them all back on the warm queue. Version 2 drops busy roads
// you can't walk along (isWalkable in placeData.ts). The phones redo a place's
// tiles once when places:get hands them a newer version than the place was built with.
const version = 2;
const maxAge = 60 * 24 * 60 * 60 * 1000;
// Longer than a whole fetch (jobBudget below), waits for the Overpass slot included.
// A crashed action cannot leave a place locked forever; completion also checks ownership.
const leaseDuration = 10 * 60 * 1000;
const requestSpacing = 1100;
// The warm queue's worker keeps a heartbeat on this sentinel row, so only one
// runs at a time. Overpass turns away callers that run several queries at once.
const workerId = -1;
// Every Overpass request, the worker's or someone opening a place, holds this slot
// while it runs (placeStreets.ts). It's taken for each request rather than a whole
// tiled download, which can run for minutes on a big suburb: when Santa Clara's held
// it for nearly three, Sunnyvale's first load gave up waiting (WALKIES-B). Longer than
// one 135-second request plus reading its answer, and a crash still frees it.
const overpassId = -2;
const overpassLease = 3 * 60 * 1000;
// Someone opening a place who finds the slot busy marks it, and background work (the
// warm queue, lore jobs) leaves it for them while they've asked this recently. They
// ask every half second while they wait.
const waitingFresh = 3000;
// But background work that's waited this long for a request gets the next one, so somebody
// opening one place after another can't hold up the queue for everyone else.
const backgroundPatience = 60_000;
// How long a fetch may take from the start of the call, Nominatim and the wait for the
// Overpass slot included: inside the app's 6-minute timeout for places:get, and inside
// the 10-minute action limit and place lease for the worker and lore jobs.
const getBudget = 5.5 * 60 * 1000;
const jobBudget = 9 * 60 * 1000;
// Seconds places:get waits for a fetch already under way. A suburb often takes a minute
// or two, and this still leaves time to fetch it if the other one fails.
const inFlightWait = 120;
// Streets are only fetched for places up to this size. Suburbs are up to 400 km² and
// Birmingham is 268; phones have asked for all of Australia (R80500) and Western
// Australia, which no tiling can fit (WALKIES-6 to -A).
const maxArea = 1_000 * 1_000_000;
// And the box around it, which is what Overpass is asked about: islands far apart can
// add up to a small area in a huge box. Birmingham's box is 520 km².
const maxBoxArea = 5_000 * 1_000_000;
// Calls to places:get and places:warm, per user per minute.
const callsPerMinute = 30;
// A place that fails to warm is tried again after these waits, about a day in all, as
// Overpass can be down for hours (over three on 10 Dec 2026). Then it's left for
// places:get to fetch when someone actually opens it, and not warmed again for a day.
const hour = 60 * 60_000;
const retryDelays = [60_000, 5 * 60_000, 30 * 60_000, 2 * hour, 4 * hour, 8 * hour, 8 * hour];
const warmGiveUp = 24 * hour;
// Failures that trying again soon won't fix: OSM has no outline for the relation, it has
// more streets than are worth caching, or they ran the Node action out of memory (Overpass
// running out says "run out of memory", and might manage it later). Matched by message, as
// an error's class is lost on its way back from the Node action.
const permanentFailure = /No boundary for this relation|Missing polygon|More than \d+ MB|ran out of memory/;
// A ConvexError is fetchPlace refusing a place that's far too big.
const isPermanent = (error: unknown) => error instanceof ConvexError || (error instanceof Error && permanentFailure.test(error.message));
// The worker's pause after a place fails, so a long queue doesn't hammer Overpass while
// it's down. With jobBudget it still fits inside the worker's lease.
const failurePause = 30_000;
// A replaced street file is kept this long, for anyone who was just given its URL.
const replacedFileLife = 15 * 60_000;
// The longest the worker sleeps while it waits for a retry to be due. A second worker
// can't start meanwhile, so it wakes this often to pick up places queued since.
const maxWait = 60_000;
// The most places one person can have on the warm queue. The biggest list a phone has sent
// so far was 439 suburbs, in Sydney, so this is two of those. Past it, the rest are
// fetched when they're opened.
const maxQueued = 1000;
// How many places one person can be fetching at once by opening them. A phone does up to
// three: one added by hand, one adding itself and one having its streets updated.
const maxOpening = 3;
// How many people the queue looks through for whose turn it is.
const maxTurns = 200;
// What a place loses when it leaves the queue.
const offQueue = { queuedAt: undefined, attempts: undefined, queuedFor: undefined };
// Someone opening a place, the warm queue's worker, or a secrets job.
const vFetcher = v.union(v.literal("person"), v.literal("worker"), v.literal("job"));
type Fetcher = Infer<typeof vFetcher>;
type Cached = { url: string; fetchedAt: number; version: number };
type Claim = { kind: "ready"; file: Id<"_storage">; fetchedAt: number }
  | { kind: "busy" } | { kind: "fetch"; lease: number } | { kind: "tooBig"; name: string };

const sleep = (ms: number) => new Promise<void>((resolve) => setTimeout(resolve, ms));
const fresh = (row: Doc<"placeData">) => row.file !== undefined && row.version === version && Date.now() - row.fetchedAt < maxAge;
// Found far too big, recently enough not to look it up again. Boundaries rarely change,
// so it's checked again after as long as a cached file lasts.
const refused = (row: Doc<"placeData">) => row.tooBigAt !== undefined && Date.now() - row.tooBigAt < maxAge;
const gaveUpLately = (row: Doc<"placeData">, now: number) => row.warmFailedAt !== undefined && now - row.warmFailedAt < warmGiveUp;
const tooBigMessage = (name: string) => `${name || "This place"} is too big to fetch streets for`;
function validateId(osmId: number) {
  if (!Number.isSafeInteger(osmId) || osmId <= 0) throw new ConvexError("Invalid OSM relation id");
}
async function rowFor(ctx: MutationCtx, osmId: number) {
  return await ctx.db.query("placeData").withIndex("by_osm", (q) => q.eq("osmId", osmId)).unique();
}

const queuedBy = (ctx: MutationCtx, userId: Id<"users"> | undefined) =>
  ctx.db.query("placeData").withIndex("by_queued_for", (q) => q.eq("queuedFor", userId).gte("queuedAt", 0));

/** Gives someone a turn on the queue, before their places go on it. Anyone with nothing on
 * it starts at the back, so queueing places one at a time gets nobody ahead. */
async function joinQueue(ctx: MutationCtx, userId: Id<"users"> | undefined) {
  const turn = await ctx.db.query("placeTurns").withIndex("by_user", (q) => q.eq("userId", userId)).unique();
  if (!turn) await ctx.db.insert("placeTurns", { userId, servedAt: Date.now() });
  else if (await queuedBy(ctx, userId).first() === null) await ctx.db.patch("placeTurns", turn._id, { servedAt: Date.now() });
}

/** How many places someone has on the queue, up to one more than they're allowed. */
async function queueLength(ctx: MutationCtx, userId: Id<"users"> | undefined) {
  const waiting = await queuedBy(ctx, userId).take(maxQueued + 1);
  return waiting.length;
}
/** Nobody in particular (secrets jobs, requeueMissing) has no limit. */
const hasRoom = async (ctx: MutationCtx, userId: Id<"users"> | undefined) =>
  userId === undefined || await queueLength(ctx, userId) < maxQueued;

/** The oldest place that's due from whoever has waited longest, so one person's long list
 * doesn't hold everyone else up. */
async function nextTurn(ctx: MutationCtx, now: number): Promise<Doc<"placeData"> | null> {
  for (const turn of await ctx.db.query("placeTurns").withIndex("by_served").take(maxTurns)) {
    const row = await queuedBy(ctx, turn.userId).first();
    if (!row) await ctx.db.delete("placeTurns", turn._id);
    else if (row.queuedAt! <= now) {
      await ctx.db.patch("placeTurns", turn._id, { servedAt: now });
      return row;
    }
  }
  return null;
}

async function claimPlace(ctx: MutationCtx, osmId: number, person: boolean, startAt = Date.now()): Promise<Claim> {
  validateId(osmId);
  // Checked each time they ask, as an account can be deleted while it waits.
  const userId = person ? await currentUserId(ctx) ?? undefined : undefined;
  if (person && userId === undefined) throw new ConvexError("Not signed in");
  const row = await rowFor(ctx, osmId);
  if (row && fresh(row)) return { kind: "ready", file: row.file!, fetchedAt: row.fetchedAt };
  if (row?.file !== undefined && row.version === version) {
    // Expired, but streets hardly change, so it's handed over now and the warm queue
    // fetches a new copy. Nobody waits on Overpass, or goes without when it's down.
    const now = Date.now();
    if (row.queuedAt === undefined && !refused(row) && !gaveUpLately(row, now) && await hasRoom(ctx, userId)) {
      await joinQueue(ctx, userId);
      await ctx.db.patch("placeData", row._id, { queuedAt: now, attempts: 0, queuedFor: userId });
      await startWorker(ctx);
    }
    return { kind: "ready", file: row.file, fetchedAt: row.fetchedAt };
  }
  if (row && refused(row)) return { kind: "tooBig", name: row.name };
  if (row?.fetchingAt !== undefined && Date.now() - row.fetchingAt < leaseDuration) return { kind: "busy" };
  if (userId !== undefined) {
    const opening = await ctx.db.query("placeData")
      .withIndex("by_fetching_for", (q) => q.eq("fetchingFor", userId).gt("fetchingAt", startAt - leaseDuration)).take(maxOpening);
    // Theirs wait for each other, as they would for someone else's fetch.
    if (opening.at(maxOpening - 1) !== undefined) return { kind: "busy" };
  }
  if (row) await ctx.db.patch("placeData", row._id, { fetchingAt: startAt, fetchingFor: userId });
  else await ctx.db.insert("placeData", { osmId, name: "", fetchedAt: 0, version, fetchingAt: startAt, fetchingFor: userId });
  return { kind: "fetch", lease: startAt };
}

/** Signed in, and not calling too often. Counts one call. */
export const allowCall = internalMutation({
  args: {}, returns: v.null(),
  handler: async (ctx) => {
    const userId = await currentUserId(ctx);
    if (userId === null) throw new ConvexError("Not signed in");
    const row = await ctx.db.query("placeCalls").withIndex("by_user", (q) => q.eq("userId", userId)).unique();
    const now = Date.now();
    const current = row !== null && now < row.windowStart + 60_000;
    if (current && row.count >= callsPerMinute) throw new ConvexError("Too many requests. Try again in a minute.");
    if (row === null) await ctx.db.insert("placeCalls", { userId, windowStart: now, count: 1 });
    else await ctx.db.patch("placeCalls", row._id, { windowStart: current ? row.windowStart : now, count: current ? row.count + 1 : 1 });
    return null;
  },
});

/** A cached place's street file, for scripts and fixtures.
 * `npx convex run places:cachedUrl '{"osmId": 11688696}'` */
export const cachedUrl = internalQuery({
  args: { osmId: v.number() }, returns: v.union(v.null(), v.string()),
  handler: async (ctx, { osmId }) => {
    const row = await ctx.db.query("placeData").withIndex("by_osm", (q) => q.eq("osmId", osmId)).unique();
    return row?.file ? await ctx.storage.getUrl(row.file) : null;
  },
});

export const claim = internalMutation({
  // `person` is someone opening the place, rather than a secrets job.
  args: { osmId: v.number(), person: v.optional(v.boolean()) },
  handler: async (ctx, { osmId, person }): Promise<Claim> => await claimPlace(ctx, osmId, person ?? false),
});

/** Ready files take one lookup. If someone else, often the warm queue trying again, is
 * already fetching it, it's worth waiting a couple of minutes for theirs. */
export const get = action({
  args: { osmId: v.number() },
  returns: v.object({ url: v.string(), fetchedAt: v.number(), version: v.number() }),
  handler: async (ctx, { osmId }): Promise<Cached> => {
    const deadline = Date.now() + getBudget;
    await ctx.runMutation(internal.places.allowCall, {});
    for (let attempt = 0; attempt <= inFlightWait; attempt++) {
      const state = await ctx.runMutation(internal.places.claim, { osmId, person: true });
      if (state.kind === "ready") {
        const url = await ctx.storage.getUrl(state.file);
        if (!url) throw new ConvexError("Place data file is missing");
        return { url, fetchedAt: state.fetchedAt, version };
      }
      if (state.kind === "tooBig") throw new ConvexError(tooBigMessage(state.name));
      if (state.kind === "fetch") return await fetchPlace(ctx, osmId, state.lease, "person", deadline);
      if (attempt < inFlightWait) await sleep(1000);
    }
    throw new ConvexError("This place is still getting ready");
  },
});

/** A place's street file for jobs with nobody signed in (lore research), fetching it
 * first if it isn't cached. Waits longer than places:get, since nobody's watching. */
export async function cachedFile(ctx: ActionCtx, osmId: number): Promise<Id<"_storage">> {
  const deadline = Date.now() + jobBudget;
  for (let attempt = 0; attempt <= 90; attempt++) {
    const state = await ctx.runMutation(internal.places.claim, { osmId });
    if (state.kind === "ready") return state.file;
    if (state.kind === "tooBig") throw new Error(tooBigMessage(state.name));
    if (state.kind === "fetch") await fetchPlace(ctx, osmId, state.lease, "job", Math.min(deadline, state.lease + jobBudget));
    else await sleep(2000);
  }
  throw new Error("This place is still getting ready");
}

/** Queues places to warm. One worker fetches them one at a time, so a long list
 * never has several Overpass queries in flight at once. Repeated lists can't
 * queue a place twice. */
export const enqueue = internalMutation({
  args: { osmIds: v.array(v.number()) }, returns: v.null(),
  handler: async (ctx, { osmIds }) => {
    const userId = await currentUserId(ctx);
    if (userId === null) throw new ConvexError("Not signed in");
    if (osmIds.length > 100) throw new ConvexError("Too many places");
    const now = Date.now();
    let queued = await queueLength(ctx, userId);
    await joinQueue(ctx, userId);
    for (const osmId of new Set(osmIds)) {
      validateId(osmId);
      const row = await rowFor(ctx, osmId);
      if (row && (fresh(row) || refused(row) || row.queuedAt !== undefined)) continue;
      if (row && gaveUpLately(row, now)) continue;
      if (queued >= maxQueued) break;
      queued++;
      if (row) await ctx.db.patch("placeData", row._id, { queuedAt: now, attempts: 0, queuedFor: userId });
      else await ctx.db.insert("placeData", { osmId, name: "", fetchedAt: 0, version, queuedAt: now, attempts: 0, queuedFor: userId });
    }
    await startWorker(ctx);
    return null;
  },
});

/** Puts every place without current street data back on the warm queue: ones that
 * failed before the queue existed, and ones cached by an older version. Run it once
 * after deploying a version bump. `npx convex run places:requeueMissing --prod` */
export const requeueMissing = internalMutation({
  args: {}, returns: v.object({ queued: v.number() }),
  handler: async (ctx) => {
    const now = Date.now();
    let queued = 0;
    await joinQueue(ctx, undefined);
    for (const row of await ctx.db.query("placeData").collect()) {
      if (row.osmId <= 0 || row.queuedAt !== undefined || refused(row) || (row.file !== undefined && row.version === version)) continue;
      await ctx.db.patch("placeData", row._id, { queuedAt: now, attempts: 0, queuedFor: undefined });
      queued++;
    }
    if (queued > 0) await startWorker(ctx);
    return { queued };
  },
});

async function startWorker(ctx: MutationCtx) {
  const worker = await rowFor(ctx, workerId);
  const now = Date.now();
  if (worker?.fetchingAt !== undefined && now - worker.fetchingAt < leaseDuration) return;
  if (worker) await ctx.db.patch("placeData", worker._id, { fetchingAt: now });
  else await ctx.db.insert("placeData", { osmId: workerId, name: "Warm queue", fetchedAt: 0, version, fetchingAt: now });
  await ctx.scheduler.runAfter(0, internal.places.drain, {});
}

type Next = { kind: "fetch"; osmId: number; lease: number } | { kind: "wait"; ms: number } | { kind: "skip" } | { kind: "done" };

/** Forgets who asked for up to `limit` places, for a deleted account. The places stay. */
export const forgetRequester = internalMutation({
  args: { userId: v.id("users"), limit: v.number() }, returns: v.number(),
  handler: async (ctx, { userId, limit }) => {
    const queued = await ctx.db.query("placeData").withIndex("by_queued_for", (q) => q.eq("queuedFor", userId)).take(limit);
    if (queued.length > 0) await joinQueue(ctx, undefined);
    for (const row of queued) await ctx.db.patch("placeData", row._id, { queuedFor: undefined });
    const opening = await ctx.db.query("placeData").withIndex("by_fetching_for", (q) => q.eq("fetchingFor", userId)).take(limit - queued.length);
    for (const row of opening) await ctx.db.patch("placeData", row._id, { fetchingFor: undefined });
    return queued.length + opening.length;
  },
});

/** The worker's next step: a place that's due, how long until one is, or done. */
export const claimNext = internalMutation({
  args: {},
  handler: async (ctx): Promise<Next> => {
    const now = Date.now();
    const worker = await rowFor(ctx, workerId);
    const first = await ctx.db.query("placeData").withIndex("by_queued", (q) => q.gte("queuedAt", 0)).first();
    if (!first) {
      if (worker) await ctx.db.patch("placeData", worker._id, { fetchingAt: undefined });
      return { kind: "done" };
    }
    if (first.queuedAt! > now) {
      // A heartbeat in the future keeps a second worker from starting while this one waits,
      // so it wakes within a minute to see places queued meanwhile for now.
      const wake = Math.min(first.queuedAt!, now + maxWait);
      if (worker) await ctx.db.patch("placeData", worker._id, { fetchingAt: wake });
      return { kind: "wait", ms: wake - now };
    }
    if (worker) await ctx.db.patch("placeData", worker._id, { fetchingAt: now });
    // Places queued before there were turns have nobody waiting for one yet.
    await joinQueue(ctx, first.queuedFor);
    // Something's due, so if nobody's turn finds it, take the oldest rather than get stuck.
    const row = await nextTurn(ctx, now) ?? first;
    if (fresh(row) || refused(row)) {
      await ctx.db.patch("placeData", row._id, offQueue);
      return { kind: "skip" };
    }
    if (row.fetchingAt !== undefined && now - row.fetchingAt < leaseDuration) {
      // Someone opening this place is fetching it right now. Look again shortly.
      await ctx.db.patch("placeData", row._id, { queuedAt: now + 30_000 });
      return { kind: "skip" };
    }
    // A fetch that's still marked but whose lease ran out never finished: the action
    // running it died (out of memory, say), so finish() never ran. That counts as a
    // failed try, so a place that kills its fetch every time is dropped like any other.
    let attempts = row.attempts ?? 0;
    if (row.fetchingAt !== undefined) {
      if (attempts >= retryDelays.length) {
        await ctx.db.patch("placeData", row._id, { ...offQueue, fetchingAt: undefined, fetchingFor: undefined, warmFailedAt: now });
        return { kind: "skip" };
      }
      attempts++;
    }
    // It stays on the queue for a lease, so it's tried again if this worker dies too.
    // finish() takes it off, or puts it back for a retry.
    await ctx.db.patch("placeData", row._id, { queuedAt: now + leaseDuration, fetchingAt: now, fetchingFor: undefined, attempts });
    return { kind: "fetch", osmId: row.osmId, lease: now };
  },
});

export const drain = internalAction({
  args: {}, returns: v.null(),
  handler: async (ctx): Promise<null> => {
    const next = await ctx.runMutation(internal.places.claimNext, {});
    if (next.kind === "done") return null;
    let pause = next.kind === "wait" ? next.ms : requestSpacing;
    if (next.kind === "fetch") {
      // finish() records a failure and queues the retry, so carry on to the next place.
      try { await fetchPlace(ctx, next.osmId, next.lease, "worker", next.lease + jobBudget); } catch (error) {
        // One that can't work says nothing about Overpass, so it doesn't slow the rest down.
        if (!isPermanent(error)) pause = failurePause;
        // Logged so a place that keeps failing can be found (WALKIES-6 and -7 couldn't say which one).
        console.warn(`Couldn't warm R${next.osmId}:`, error instanceof Error ? error.message : error);
      }
    }
    await ctx.scheduler.runAfter(pause, internal.places.drain, {});
    return null;
  },
});

/** Starts the worker again if it died with places still queued (crons.ts). The queue
 * only starts it when something's enqueued, so otherwise it would wait for a new list. */
export const resumeWorker = internalMutation({
  args: {}, returns: v.null(),
  handler: async (ctx) => {
    const queued = await ctx.db.query("placeData").withIndex("by_queued", (q) => q.gte("queuedAt", 0)).first();
    // startWorker leaves a worker alone while its heartbeat is inside the lease.
    if (queued) await startWorker(ctx);
    return null;
  },
});

export const warm = action({
  args: { osmIds: v.array(v.number()) }, returns: v.null(),
  handler: async (ctx, args): Promise<null> => {
    await ctx.runMutation(internal.places.allowCall, {});
    return await ctx.runMutation(internal.places.enqueue, args);
  },
});

/** A sentinel (osmId 0) shares the Nominatim throttle across all users and jobs.
 * Check at execution time, since scheduled actions may start later than requested. */
export const nominatimSlot = internalMutation({
  args: {}, returns: v.number(),
  handler: async (ctx) => {
    const row = await rowFor(ctx, 0);
    const now = Date.now();
    const wait = row ? row.fetchedAt + requestSpacing - now : 0;
    if (wait > 0) return wait;
    if (row) await ctx.db.patch("placeData", row._id, { fetchedAt: now });
    else await ctx.db.insert("placeData", { osmId: 0, name: "Nominatim throttle", fetchedAt: now, version });
    return 0;
  },
});

/** Takes the Overpass slot for one request, or says how long to wait before asking
 * again. `interactive` is someone opening a place, who goes ahead of background work until
 * it's been waiting since over a minute ago (`since`). */
export const takeOverpass = internalMutation({
  args: { lease: v.number(), interactive: v.optional(v.boolean()), since: v.optional(v.number()) }, returns: v.number(),
  handler: async (ctx, { lease, interactive, since }) => {
    const row = await rowFor(ctx, overpassId);
    const now = Date.now();
    const overdue = !interactive && since !== undefined && now - since >= backgroundPatience;
    if (row?.fetchingAt !== undefined && now - row.fetchingAt < overpassLease) {
      if (interactive) await ctx.db.patch("placeData", row._id, { waitingAt: now });
      else if (overdue) await ctx.db.patch("placeData", row._id, { overdueAt: now });
      return interactive ? 500 : 2000;
    }
    if (interactive && row?.overdueAt !== undefined && now - row.overdueAt < waitingFresh) {
      await ctx.db.patch("placeData", row._id, { waitingAt: now });
      return 500;
    }
    // Free, but someone opening a place is waiting for it: let them have it. Only
    // background work steps aside. Someone else opening a place takes their next tile
    // straight away, so two people's downloads go one after the other rather than
    // tile by tile, where both could run out of time.
    if (!interactive && !overdue && row?.waitingAt !== undefined && now - row.waitingAt < waitingFresh) return 2000;
    if (row) await ctx.db.patch("placeData", row._id, { fetchingAt: lease, ...(interactive ? {} : { overdueAt: undefined }) });
    else await ctx.db.insert("placeData", { osmId: overpassId, name: "Overpass slot", fetchedAt: 0, version, fetchingAt: lease });
    return 0;
  },
});

export const releaseOverpass = internalMutation({
  args: { lease: v.number() }, returns: v.null(),
  handler: async (ctx, { lease }) => {
    const row = await rowFor(ctx, overpassId);
    if (row?.fetchingAt === lease) await ctx.db.patch("placeData", row._id, { fetchingAt: undefined });
    return null;
  },
});

export const deleteReplacedFile = internalMutation({
  args: { file: v.id("_storage") }, returns: v.null(),
  handler: async (ctx, { file }) => {
    const row = await ctx.db.query("replacedStreetFiles").withIndex("by_file", (q) => q.eq("file", file)).unique();
    if (!row) return null;
    await ctx.db.delete("replacedStreetFiles", row._id);
    await ctx.storage.delete(file);
    return null;
  },
});

export const finish = internalMutation({
  args: {
    osmId: v.number(), lease: v.number(), name: v.optional(v.string()), file: v.optional(v.id("_storage")), fetchedAt: v.optional(v.number()),
    // Far too big to fetch: remembered, so it isn't retried or looked up again for a while.
    tooBig: v.optional(v.boolean()),
    // Who was fetching it: the warm queue's worker unless it says otherwise.
    by: v.optional(vFetcher),
    // It failed in a way that trying again won't fix.
    permanent: v.optional(v.boolean()),
  },
  returns: v.boolean(),
  handler: async (ctx, { osmId, lease, name, file, fetchedAt, tooBig, by = "worker", permanent }) => {
    const row = await rowFor(ctx, osmId);
    if (!row || row.fetchingAt !== lease) {
      if (file) await ctx.storage.delete(file);
      return false;
    }
    if (file) {
      await ctx.db.patch("placeData", row._id, {
        name: name ?? row.name, file, fetchedAt: fetchedAt ?? Date.now(), version,
        ...offQueue, fetchingAt: undefined, fetchingFor: undefined, tooBigAt: undefined, warmFailedAt: undefined,
      });
      if (row.file) {
        await ctx.db.insert("replacedStreetFiles", { file: row.file });
        await ctx.scheduler.runAfter(replacedFileLife, internal.places.deleteReplacedFile, { file: row.file });
      }
    } else if (by !== "worker" && !tooBig && !permanent) {
      // Nobody tries again for a person, so the warm queue does, and it's there when they
      // come back. Secrets jobs have retries of their own. If it's on the queue already it
      // keeps its place and its tries.
      const queue = by === "person" && row.queuedAt === undefined && await hasRoom(ctx, row.fetchingFor);
      if (queue) await joinQueue(ctx, row.fetchingFor);
      await ctx.db.patch("placeData", row._id, {
        fetchingAt: undefined, fetchingFor: undefined,
        ...(queue ? { queuedAt: Date.now() + retryDelays[0], attempts: 1, queuedFor: row.fetchingFor } : {}),
      });
      if (by === "person") await startWorker(ctx);
    } else {
      // Keep an older file on refresh failure, but allow the next call to retry.
      // Places the warm queue asked for go back on it after a wait, a few times.
      const attempts = row.attempts;
      const retry = !tooBig && !permanent && attempts !== undefined && attempts < retryDelays.length;
      // The warm queue's last try, or no point in one: given up on until tomorrow.
      const gaveUp = permanent || (!tooBig && attempts !== undefined && !retry);
      await ctx.db.patch("placeData", row._id, {
        ...(tooBig ? { tooBigAt: Date.now(), name: name ?? row.name } : {}),
        ...(gaveUp ? { warmFailedAt: Date.now() } : {}),
        fetchingAt: undefined, fetchingFor: undefined,
        ...(retry ? { queuedAt: Date.now() + retryDelays[attempts], attempts: attempts + 1 } : offQueue),
      });
    }
    return true;
  },
});

/** A Nominatim request ("lookup", "search"), after waiting its turn in the shared throttle. */
export async function nominatim(ctx: ActionCtx, endpoint: string, params: Record<string, string>): Promise<unknown> {
  const deadline = Date.now() + 30_000;
  while (true) {
    const wait = await ctx.runMutation(internal.places.nominatimSlot, {});
    if (wait === 0) break;
    if (Date.now() + wait > deadline) throw new Error("Nominatim is busy");
    await sleep(wait);
  }
  return await fetchJSON(`https://nominatim.openstreetmap.org/${endpoint}?${new URLSearchParams(params)}`, 15_000);
}

/** `deadline` is when the whole fetch has to be done by; the Overpass download is fitted
 * into what's left of it. */
async function fetchPlace(ctx: ActionCtx, osmId: number, lease: number, by: Fetcher, deadline: number): Promise<Cached> {
  try {
    const params = { osm_ids: `R${osmId}`, format: "jsonv2", polygon_geojson: "1", polygon_threshold: "0.0001" };
    const { name, boundary } = boundaryFromNominatim(await nominatim(ctx, "lookup", params), osmId);
    if (boundaryArea(boundary) > maxArea || boxArea(boundaryBox(boundary)) > maxBoxArea) {
      await ctx.runMutation(internal.places.finish, { osmId, lease, name, tooBig: true });
      throw new ConvexError(tooBigMessage(name));
    }
    // Overpass's answer is parsed and stored in Node (placeStreets.ts): it can be far
    // bigger than this runtime's 64 MB. It takes the Overpass slot for each request.
    const file = await ctx.runAction(internal.placeStreets.download, { boundary: JSON.stringify(boundary), deadline, interactive: by === "person" });
    const fetchedAt = Date.now();
    const saved = await ctx.runMutation(internal.places.finish, { osmId, lease, name, file, fetchedAt });
    if (!saved) throw new Error("Place fetch lease expired");
    const url = await ctx.storage.getUrl(file);
    if (!url) throw new Error("Place data file is missing");
    return { url, fetchedAt, version };
  } catch (error) {
    await ctx.runMutation(internal.places.finish, { osmId, lease, by, permanent: isPermanent(error) });
    // Names the relation, so the error in Sentry says which place failed.
    if (error instanceof Error && !(error instanceof ConvexError)) error.message = `R${osmId}: ${error.message}`;
    throw error;
  }
}
