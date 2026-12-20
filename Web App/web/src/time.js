// The server sends PocketBase datetimes ("2006-01-02 15:04:05.000Z"); Safari
// won't parse those without the T, hence the swap.
export function fmtTime(ts) {
  return ts ? new Date(ts.replace(" ", "T")).toLocaleString() : "—";
}
