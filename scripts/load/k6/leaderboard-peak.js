import exec from 'k6/execution';
import http from 'k6/http';
import { apiKeys, authHeaders, baseUrl, numberEnv } from './lib/config.js';
import { keyIndex } from './lib/leaderboard.js';
import { recordResponse } from './lib/metrics.js';
import { summarize } from './lib/summary.js';
import { slaThresholds } from './lib/thresholds.js';
import { leaderboardUrl } from './lib/urls.js';

const BASE = baseUrl();
const KEYS = apiKeys();
const RATE = numberEnv('CTT_LOAD_LEADERBOARD_RATE', KEYS.length * 40);
const DURATION = __ENV.CTT_LOAD_LEADERBOARD_DURATION || '1m';
const VUS = numberEnv('CTT_LOAD_LEADERBOARD_VUS', 10);
const DIMENSION = __ENV.CTT_LOAD_LEADERBOARD_DIMENSION || 'TOTAL';
const PERIOD = __ENV.CTT_LOAD_LEADERBOARD_PERIOD || '';
const LANGUAGE = __ENV.CTT_LOAD_LEADERBOARD_LANGUAGE || '';
const LIMIT = numberEnv('CTT_LOAD_LEADERBOARD_LIMIT', 20);

export const options = {
  scenarios: {
    leaderboard_peak: {
      executor: 'constant-arrival-rate',
      rate: RATE,
      timeUnit: '1m',
      duration: DURATION,
      preAllocatedVUs: VUS,
      maxVUs: VUS * 2,
      gracefulStop: '10s',
    },
  },
  thresholds: slaThresholds(),
  summaryTrendStats: ['avg', 'min', 'med', 'p(90)', 'p(95)', 'max'],
};

const URL = leaderboardUrl(BASE, {
  dimension: DIMENSION,
  period: PERIOD,
  language: LANGUAGE,
  limit: LIMIT,
});

// The global per-scenario iteration index spreads iterations evenly over the
// keys regardless of how k6 schedules VUs. The runner refuses a total rate
// whose per-key share would cross the 60/min per-account bucket.
export default function () {
  const key = KEYS[keyIndex(exec.scenario.iterationInTest, KEYS.length)];
  const response = http.get(URL, {
    headers: authHeaders(key),
    tags: { endpoint: 'leaderboard' },
  });
  recordResponse(response);
}

export function handleSummary(data) {
  return summarize(data);
}
