// Where Walkies' newest App Store versions are up to, and whether there's one to release.
const CONNECT = "https://appstoreconnect.apple.com/apps/6826001880/distribution";

const WORDS = {
  READY_FOR_DISTRIBUTION: "Live",
  PENDING_DEVELOPER_RELEASE: "Approved, waiting for you to release it",
  PENDING_APPLE_RELEASE: "Approved, on its way out",
  WAITING_FOR_REVIEW: "Waiting for review",
  IN_REVIEW: "In review",
  REJECTED: "Rejected",
  METADATA_REJECTED: "Rejected for its listing",
  DEVELOPER_REJECTED: "Pulled from review",
  PREPARE_FOR_SUBMISSION: "Not submitted yet",
};

const needsMike = (state) => state === "PENDING_DEVELOPER_RELEASE" || state.endsWith("REJECTED");

export async function read({ panel, run }) {
  const { versions } = JSON.parse(await run("versions"));
  if (panel === "release") return { show: versions[0]?.state === "PENDING_DEVELOPER_RELEASE" };
  return {
    show: versions.length > 0,
    badge: versions[0] && needsMike(versions[0].state) ? 1 : 0,
    items: versions.slice(0, 3).map((v) => ({
      title: v.version,
      detail: WORDS[v.state] ?? v.state,
      url: CONNECT,
      icon: "app.badge",
      tone: needsMike(v.state) ? "attention" : v.state === "READY_FOR_DISTRIBUTION" ? "done" : undefined,
    })),
  };
}
