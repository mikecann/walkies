// "Update Dad's phone" shows while the phone is on the Wi-Fi with wireless debugging on.
export async function read({ run }) {
  return { show: Number((await run("pixel")).trim()) > 0 };
}
