// The leaderboard peak must spread iterations evenly over its API keys. The
// global per-scenario iteration index does that regardless of how k6 schedules
// VUs; assigning keys by VU id can leave one account carrying more traffic and
// crossing its per-account bucket.
export function keyIndex(iterationInTest, keyCount) {
  if (!Number.isInteger(keyCount) || keyCount < 1) {
    throw new RangeError('keyCount must be a positive integer');
  }
  const iteration =
    Number.isInteger(iterationInTest) && iterationInTest >= 0 ? iterationInTest : 0;
  return iteration % keyCount;
}
