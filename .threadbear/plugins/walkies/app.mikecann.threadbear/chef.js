// What people have asked for in Chef: the panel, and the button for building the next one.

// A refinement is Chef's agent asking the requester a question, and a merged one lives on in the
// request it went into, so neither is a request to build.
const isRequest = (r) => r.kind !== "refinement" && !r.mergedInto;
const isOpen = (r) => isRequest(r) && r.state !== "completed" && r.state !== "rejected";

const STAGE = {
  submitted: "Needs your OK",
  requested: "Ready to build",
  planned: "Planned",
  inProgress: "Being built",
};

// "5d" at the end of a row: how long ago, as short as it'll go.
function ago(ms) {
  const mins = Math.max(0, (Date.now() - ms) / 60_000);
  if (mins < 60) return `${Math.max(1, Math.round(mins))}m`;
  if (mins < 60 * 24) return `${Math.round(mins / 60)}h`;
  const days = Math.round(mins / (60 * 24));
  if (days < 14) return `${days}d`;
  if (days < 60) return `${Math.round(days / 7)}w`;
  return `${Math.round(days / 30)}mo`;
}

// Chef cuts a long first sentence off with "…" to make a title; the description is the whole
// thing, and the panel cuts it to fit.
const titleOf = (r) => (r.title && !r.title.endsWith("…") ? r.title : r.description || r.title || `#${r.number}`).trim();

export async function read({ panel, run }) {
  const all = (await run("requests"))
    .split("\n")
    .filter((line) => line.startsWith("{"))
    .map((line) => JSON.parse(line))
    .filter(isRequest);
  const open = all.filter(isOpen).sort((a, b) => a._creationTime - b._creationTime);
  if (panel === "build-next") return { show: open.length > 0, badge: open.length };

  // Mike picked this layout on 5 Nov 2026: Waiting and Shipped under headings with counts, what
  // changed on two lines, and how long ago at the end. With nothing waiting there's no Waiting
  // heading at all.
  const shipped = all.filter((r) => r.state === "completed" && r.changelog).sort((a, b) => (b.completedAt ?? 0) - (a.completedAt ?? 0));
  return {
    badge: open.length,
    items: [
      ...open.map((r) => {
        const title = titleOf(r);
        const asked = r.description && r.description.trim() !== title ? ` ${r.description.trim()}` : "";
        return {
          title,
          detail: `${STAGE[r.state] ?? r.state}.${asked}`,
          tone: "attention",
          section: `Waiting · ${open.length}`,
          trailing: ago(r._creationTime),
        };
      }),
      ...shipped.slice(0, 40).map((r) => ({
        title: titleOf(r),
        detail: r.changelog,
        tone: "done",
        section: `Shipped · ${shipped.length}`,
        trailing: r.completedAt ? ago(r.completedAt) : undefined,
      })),
    ],
  };
}
