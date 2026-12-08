import { ConvexError, v } from "convex/values";
import { mutation, query, type MutationCtx, type QueryCtx } from "./_generated/server";
import { currentUserId } from "./users";
import type { Id } from "./_generated/dataModel";
import { mergeLedgers, parseLedger } from "./progression";
import { noticePlace, noticeWalk } from "./lore";
import { placeAdded } from "./devices";

async function requireUser(ctx: QueryCtx | MutationCtx) {
  const userId = await currentUserId(ctx);
  if (userId === null) throw new ConvexError("Not signed in");
  return userId;
}

/**
 * A file the caller can save a walk or place with: a fresh upload nothing points at yet,
 * or the one already on the row being saved. Without this, the id of someone else's file
 * (a street file from places:get, a secret's picture from lore:forPlace) would be taken
 * over and then deleted by the next save. Anyone can get an account now (guests), so
 * that's anyone on the internet.
 */
async function requireOwnFile(ctx: MutationCtx, file: Id<"_storage">, current?: Id<"_storage">) {
  if (file === current) return;
  const used =
    (await ctx.db.query("walks").withIndex("by_file", (q) => q.eq("file", file)).first()) ??
    (await ctx.db.query("places").withIndex("by_file", (q) => q.eq("file", file)).first()) ??
    (await ctx.db.query("placeData").withIndex("by_file", (q) => q.eq("file", file)).first()) ??
    (await ctx.db.query("loreEntries").withIndex("by_sticker", (q) => q.eq("stickerFile", file)).first());
  if (used !== null) throw new ConvexError("That file is already in use");
}

/** Where to upload a walk or city file before saving it. */
export const generateUploadUrl = mutation({
  args: {},
  returns: v.string(),
  handler: async (ctx) => {
    await requireUser(ctx);
    return await ctx.storage.generateUploadUrl();
  },
});

/** Replaces a finished walk so its raw GPS survives while derived coverage is rebuilt. */
export const saveWalk = mutation({
  args: {
    gridVersion: v.literal(2),
    clientId: v.string(),
    startedAt: v.number(),
    endedAt: v.number(),
    distance: v.number(),
    newTiles: v.number(),
    /** Left out by older phones, and while the motion chip hasn't answered yet. */
    steps: v.optional(v.number()),
    file: v.id("_storage"),
  },
  returns: v.null(),
  handler: async (ctx, { gridVersion: _gridVersion, ...walk }) => {
    const userId = await requireUser(ctx);
    const existing = await ctx.db
      .query("walks")
      .withIndex("by_user_client", (q) => q.eq("userId", userId).eq("clientId", walk.clientId))
      .unique();
    await requireOwnFile(ctx, walk.file, existing?.file);
    if (existing !== null) {
      // A walk's end never moves earlier, so this is an older copy: a phone restored from
      // a backup taken mid-walk closes that walk at its last restored fix. The account
      // keeps the whole walk.
      if (walk.endedAt < existing.endedAt) {
        if (walk.file !== existing.file) await ctx.storage.delete(walk.file);
        return null;
      }
      await ctx.db.patch("walks", existing._id, walk);
      if (existing.file !== walk.file) await ctx.storage.delete(existing.file);
      return null;
    }
    const walkId = await ctx.db.insert("walks", { userId, ...walk });
    // A first walk arrives after the places it went through (the phones upload those
    // first), so they get another look now there's a walk to show for them (lore.ts).
    await noticeWalk(ctx, userId, walkId);
    return null;
  },
});

/** Saves a city, keeping whichever copy is newest. */
export const savePlace = mutation({
  args: {
    gridVersion: v.literal(2),
    clientId: v.string(),
    name: v.string(),
    createdAt: v.number(),
    updatedAt: v.number(),
    file: v.id("_storage"),
  },
  returns: v.null(),
  handler: async (ctx, { gridVersion: _gridVersion, ...place }) => {
    const userId = await requireUser(ctx);
    const existing = await ctx.db
      .query("places")
      .withIndex("by_user_client", (q) => q.eq("userId", userId).eq("clientId", place.clientId))
      .unique();
    await requireOwnFile(ctx, place.file, existing?.file);
    // A copy from before the place was deleted (another phone that still had it, say) stays
    // deleted. One created since is the same suburb added again. The deletion is kept
    // either way, so an old copy that turns up after the re-add still can't replace it.
    const deletion = await findDeletion(ctx, userId, place.clientId);
    if (deletion !== null && place.createdAt <= deletion.deletedAt) {
      await ctx.storage.delete(place.file);
      return null;
    }
    if (existing === null) {
      const placeId = await ctx.db.insert("places", { userId, ...place });
      await noticePlace(ctx, (await ctx.db.get("places", placeId))!);
      await placeAdded(ctx, userId, place.name);
    } else if (place.updatedAt > existing.updatedAt) {
      // The newest creation wins, so a delete from before a re-add can't take it.
      const createdAt = Math.max(existing.createdAt, place.createdAt);
      await ctx.db.patch("places", existing._id, { name: place.name, createdAt, updatedAt: place.updatedAt, file: place.file });
      if (existing.file !== place.file) await ctx.storage.delete(existing.file);
      // Saving after a walk is how the server hears where someone walked (lore.ts).
      await noticePlace(ctx, { ...existing, file: place.file });
    } else {
      if (place.createdAt > existing.createdAt) await ctx.db.patch("places", existing._id, { createdAt: place.createdAt });
      if (place.file !== existing.file) await ctx.storage.delete(place.file);
    }
    return null;
  },
});

async function findDeletion(ctx: QueryCtx | MutationCtx, userId: Id<"users">, clientId: string) {
  return await ctx.db
    .query("deletedPlaces")
    .withIndex("by_user_client", (q) => q.eq("userId", userId).eq("clientId", clientId))
    .unique();
}

/**
 * Deletes a place from the account, and remembers it so the account's other phones drop
 * their copies too. `deletedAt` is when the phone deleted it; older phones leave it out.
 * A copy added again since (on another phone, say) stays.
 */
export const deletePlace = mutation({
  args: { gridVersion: v.literal(2), clientId: v.string(), deletedAt: v.optional(v.number()) },
  returns: v.null(),
  handler: async (ctx, { clientId, deletedAt: sent }) => {
    const userId = await requireUser(ctx);
    const existing = await ctx.db
      .query("places")
      .withIndex("by_user_client", (q) => q.eq("userId", userId).eq("clientId", clientId))
      .unique();
    // A phone whose clock runs fast mustn't delete re-adds that come after. Never later
    // than now, unless the copy it deleted says it was made later (that phone's clock).
    const now = Date.now();
    const deletedAt = Math.min(sent ?? now, Math.max(now, existing?.createdAt ?? 0));
    const deletion = await findDeletion(ctx, userId, clientId);
    if (deletion === null) await ctx.db.insert("deletedPlaces", { userId, clientId, deletedAt });
    else if (deletedAt > deletion.deletedAt) await ctx.db.patch("deletedPlaces", deletion._id, { deletedAt });
    if (existing !== null && existing.createdAt <= deletedAt) {
      await ctx.db.delete("places", existing._id);
      await ctx.storage.delete(existing.file);
    }
    return null;
  },
});

/** Records found secrets, keeping the earliest time each was found. */
export const saveSecrets = mutation({
  args: { gridVersion: v.literal(2), secrets: v.array(v.object({ secretId: v.string(), foundAt: v.number() })) },
  returns: v.null(),
  handler: async (ctx, { secrets }) => {
    const userId = await requireUser(ctx);
    for (const { secretId, foundAt } of secrets) {
      const existing = await ctx.db
        .query("secrets")
        .withIndex("by_user_secret", (q) => q.eq("userId", userId).eq("secretId", secretId))
        .unique();
      if (existing === null) {
        await ctx.db.insert("secrets", { userId, secretId, foundAt });
      } else if (foundAt < existing.foundAt) {
        await ctx.db.patch("secrets", existing._id, { foundAt });
      }
    }
    return null;
  },
});

/** The stored copy wins duplicate ids and claims; equipment uses its own clock. */
export const saveProgress = mutation({
  args: { gridVersion: v.literal(2), ledger: v.string() },
  returns: v.null(),
  handler: async (ctx, { ledger }) => {
    const userId = await requireUser(ctx);
    const incoming = parseLedger(ledger);
    const existing = await ctx.db.query("progress").withIndex("by_user", (q) => q.eq("userId", userId)).unique();
    const merged = existing === null ? mergeLedgers(incoming, incoming) : mergeLedgers(parseLedger(existing.ledger), incoming);
    const data = { ledger: JSON.stringify(merged), updatedAt: Date.now() };
    if (existing === null) await ctx.db.insert("progress", { userId, ...data });
    else await ctx.db.patch("progress", existing._id, data);
    return null;
  },
});

/**
 * Everything the server has for the signed-in user, without the walk and city
 * contents. The phone downloads only the files it's missing. With `walkUrls: false`
 * walks come without links, and the phone asks `walkUrls` for the ones it hasn't got.
 */
export const snapshot = query({
  args: { walkUrls: v.optional(v.boolean()) },
  returns: v.object({
    walks: v.array(v.object({
      clientId: v.string(),
      url: v.union(v.string(), v.null()),
      /** So a phone that already has the walk can fill in steps that came later. */
      steps: v.optional(v.number()),
    })),
    places: v.array(
      v.object({ clientId: v.string(), updatedAt: v.number(), url: v.union(v.string(), v.null()) }),
    ),
    secrets: v.array(v.object({ secretId: v.string(), foundAt: v.number() })),
    progress: v.union(v.string(), v.null()),
    /** Places deleted on purpose: a phone drops its copy if it was created before then. */
    deletedPlaces: v.array(v.object({ clientId: v.string(), deletedAt: v.number() })),
  }),
  handler: async (ctx, { walkUrls }) => {
    const userId = await requireUser(ctx);
    const [walks, places, secrets, progress, deletedPlaces] = await Promise.all([
      ctx.db.query("walks").withIndex("by_user_client", (q) => q.eq("userId", userId)).collect(),
      ctx.db.query("places").withIndex("by_user_client", (q) => q.eq("userId", userId)).collect(),
      ctx.db.query("secrets").withIndex("by_user_secret", (q) => q.eq("userId", userId)).collect(),
      ctx.db.query("progress").withIndex("by_user", (q) => q.eq("userId", userId)).unique(),
      // One per suburb someone deleted on purpose. All of them, or a phone could miss one.
      ctx.db.query("deletedPlaces").withIndex("by_user_client", (q) => q.eq("userId", userId)).collect(),
    ]);
    return {
      walks: await Promise.all(walks.map(async (w) => ({
        clientId: w.clientId, url: walkUrls === false ? null : await ctx.storage.getUrl(w.file),
        ...(w.steps === undefined ? {} : { steps: w.steps }),
      }))),
      places: await Promise.all(
        places.map(async (p) => ({ clientId: p.clientId, updatedAt: p.updatedAt, url: await ctx.storage.getUrl(p.file) })),
      ),
      secrets: secrets.map((s) => ({ secretId: s.secretId, foundAt: s.foundAt })),
      progress: progress?.ledger ?? null,
      deletedPlaces: deletedPlaces.map((d) => ({ clientId: d.clientId, deletedAt: d.deletedAt })),
    };
  },
});

/** Download links for these walks, for the ones the phone hasn't got. */
export const walkUrls = query({
  args: { clientIds: v.array(v.string()) },
  returns: v.array(v.object({ clientId: v.string(), url: v.union(v.string(), v.null()) })),
  handler: async (ctx, { clientIds }) => {
    const userId = await requireUser(ctx);
    if (clientIds.length > 100) throw new ConvexError("Too many walks");
    const found = [];
    for (const clientId of new Set(clientIds)) {
      const walk = await ctx.db.query("walks").withIndex("by_user_client", (q) => q.eq("userId", userId).eq("clientId", clientId)).unique();
      if (walk) found.push({ clientId, url: await ctx.storage.getUrl(walk.file) });
    }
    return found;
  },
});
