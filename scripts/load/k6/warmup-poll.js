import http from 'k6/http';
import { check } from 'k6';

import { apiKey, authHeaders, baseUrl, numberEnv, required } from './lib/config.js';
import { pullBody, pullUrl } from './lib/urls.js';

const BASE = baseUrl();
const KEY = apiKey();
const DEVICE_ID = required('CTT_LOAD_DEVICE_ID');
const VUS = numberEnv('CTT_LOAD_WARMUP_VUS', 10);
const ROUNDS = numberEnv('CTT_LOAD_WARMUP_ROUNDS', 3);
const START_CURSOR = numberEnv('CTT_LOAD_STEADY_CURSOR', 0);

// Pay the authenticated request path's one-time cost while the old colour
// still serves. The steady load's first concurrent burst otherwise pays JIT
// and lazy class loading after the edge has already moved (P5.2 measured
// ~500 ms p95 on the first ten pulls, then ~70-100 ms on the next).
export const options = {
  discardResponseBodies: false,
  scenarios: {
    warmup: {
      executor: 'per-vu-iterations',
      vus: VUS,
      iterations: ROUNDS,
      maxDuration: '2m',
      gracefulStop: '5s',
    },
  },
  thresholds: {
    checks: ['rate==1'],
    http_req_failed: ['rate==0'],
  },
  summaryTrendStats: ['avg', 'p(95)', 'max'],
};

export default function () {
  const response = http.post(pullUrl(BASE), pullBody({ deviceId: DEVICE_ID, cursor: START_CURSOR }), {
    headers: authHeaders(KEY),
    tags: { endpoint: 'sync-pull-warmup' },
  });

  check(response, {
    'warmup status is 200': (r) => r.status === 200,
    'warmup response carries the next cursor': (r) => {
      try {
        return typeof r.json('data.nextCursor') === 'number';
      } catch (e) {
        return false;
      }
    },
  });
}
