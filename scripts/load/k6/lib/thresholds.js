import { numberEnv } from './config.js';

// The p95 contract is the same 300 ms the observability rules use. The error
// budgets are deliberately stricter than the 5xx SLO: a load run is a
// controlled experiment, so a small failure rate is a finding, not noise.
export function slaThresholds() {
  return {
    http_req_duration: [`p(95)<${numberEnv('CTT_LOAD_P95_MS', 300)}`],
    server_errors: [`rate<${numberEnv('CTT_LOAD_SERVER_ERROR_RATE', 0.005)}`],
    rate_limited: [`rate<${numberEnv('CTT_LOAD_RATE_LIMITED_RATE', 0.001)}`],
    client_errors: [`rate<${numberEnv('CTT_LOAD_CLIENT_ERROR_RATE', 0.0001)}`],
  };
}
