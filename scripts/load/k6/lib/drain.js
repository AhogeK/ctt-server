// The drain only means something when every page advanced the cursor and the
// last page said hasMore=false. A run that stopped at the requested page count
// while the server still had more, or one whose cursor stalled, did not drain
// the device and must not be reported as complete.
export function isDrainComplete({ pages, expectedPages, hasMore, stalled }) {
  return !stalled && !hasMore && pages === expectedPages;
}
