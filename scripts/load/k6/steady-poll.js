import http from 'k6/http';
import { sleep } from 'k6';
import { apiKey, authHeaders, baseUrl, numberEnv, required } from './lib/config.js';
import { recordResponse } from './lib/metrics.js';
import { summarize } from './lib/summary.js';
import { slaThresholds } from './lib/thresholds.js';
import { pullBody, pullUrl } from './lib/urls.js';

const BASE = baseUrl();
const KEY = apiKey();
const DEVICE_ID = required('CTT_LOAD_DEVICE_ID');
const VUS = numberEnv('CTT_LOAD_VUS', 10);
const INTERVAL_S = numberEnv('CTT_LOAD_POLL_INTERVAL_S', 15);
const START_CURSOR = numberEnv('CTT_LOAD_STEADY_CURSOR', 0);
const DURATION = __ENV.CTT_LOAD_DURATION || '5m';

// Every VU polls the same CTT_LOAD_DEVICE_ID, so this is one device's cursor
// under fleet-shaped request pressure. A VU keeps its own cursor, the way a
// plugin process does. The server's watermark is monotonic, so a restarted
// client falls back to the server-side cursor on the next page without
// rewinding anything.
let cursor = START_CURSOR;

export const options = {
  scenarios: {
    steady_poll: {
      executor: 'constant-vus',
      vus: VUS,
      duration: DURATION,
      gracefulStop: '10s',
    },
  },
  thresholds: slaThresholds(),
  summaryTrendStats: ['avg', 'min', 'med', 'p(90)', 'p(95)', 'max'],
};

export default function () {
  const started = Date.now();
  const response = http.post(pullUrl(BASE), pullBody({ deviceId: DEVICE_ID, cursor }), {
    headers: authHeaders(KEY),
    tags: { endpoint: 'sync-pull' },
  });
  recordResponse(response);
  if (response.status === 200) {
    const next = response.json('data.nextCursor');
    if (typeof next === 'number') {
      cursor = next;
    }
  }
  const elapsed = (Date.now() - started) / 1000;
  if (elapsed < INTERVAL_S) {
    sleep(INTERVAL_S - elapsed);
  }
}

export function handleSummary(data) {
  return summarize(data);
}
