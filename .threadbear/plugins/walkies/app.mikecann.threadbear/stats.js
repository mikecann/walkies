// Walkies' headline numbers from production: people, walks, suburbs, secrets and the suburb
// research. `stats:overview` (convex/stats.ts) gives counts only, and uses this Mac's Convex login.
const DASHBOARD = "https://dashboard.convex.dev/d/savory-bee-296";

// 18400 as "18,400". A plugin's script has no Intl, so toLocaleString leaves the commas out.
const count = (n) => {
  const [whole, part] = String(n).split(".");
  return whole.replace(/\B(?=(\d{3})+$)/g, ",") + (part ? `.${part}` : "");
};
const plural = (n, one, many = `${one}s`) => `${count(n)} ${n === 1 ? one : many}`;

export async function read({ run }) {
  const out = await run("overview");
  const o = JSON.parse(out.slice(out.indexOf("{")));
  const research = Object.entries(o.lore.places)
    .sort(([, a], [, b]) => b - a)
    .map(([kind, n]) => `${n} ${kind}`)
    .join(" · ");
  const items = [
    {
      title: plural(o.users.total, "person", "people"),
      detail: `${o.users.new7d} new this week · ${o.users.walked7d} walked this week · ${o.users.walked30d} this month`,
      icon: "person.2",
      url: `${DASHBOARD}/data?table=users`,
    },
    {
      title: plural(o.walks.total, "walk"),
      detail: `${o.walks.last7d} this week · ${count(o.walks.km)} km · ${count(o.walks.tiles)} tiles`,
      icon: "figure.walk",
    },
    { title: plural(o.regions.suburbs, "suburb"), detail: `${plural(o.regions.places, "place")} added by people`, icon: "map" },
    { title: `${plural(o.secretsFound, "secret")} found`, icon: "sparkles" },
    { title: plural(o.teams, "team"), icon: "person.3" },
    {
      title: research ? `Research: ${research}` : "Research: none yet",
      detail: `$${o.lore.spentThisMonth.toFixed(2)} this month`,
      icon: "books.vertical",
    },
  ];
  if (o.lore.waitingForMike > 0)
    items.push({ title: `${plural(o.lore.waitingForMike, "secret")} waiting for your OK`, icon: "checkmark.seal", tone: "attention" });
  if (o.deletionsInProgress > 0)
    items.push({ title: `${plural(o.deletionsInProgress, "account deletion")} in progress`, icon: "trash", tone: "attention" });
  return {
    badge: o.lore.waitingForMike,
    summary: `${plural(o.users.total, "person", "people")} · ${plural(o.walks.total, "walk")} · ${plural(o.regions.suburbs, "suburb")}`,
    items,
  };
}
