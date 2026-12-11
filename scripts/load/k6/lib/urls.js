export function trimBase(base) {
  if (typeof base !== 'string' || base.trim().length === 0) {
    throw new TypeError('base URL is required');
  }
  return base.trim().replace(/\/+$/, '');
}

export function pullUrl(base) {
  return `${trimBase(base)}/api/v1/sync/pull`;
}

export function leaderboardUrl(base, options) {
  const dimension = options.dimension;
  if (typeof dimension !== 'string' || dimension.length === 0) {
    throw new TypeError('leaderboard dimension is required');
  }
  const params = [`dimension=${encodeURIComponent(dimension)}`];
  if (options.limit !== undefined && options.limit !== null && options.limit !== '') {
    params.push(`limit=${encodeURIComponent(options.limit)}`);
  }
  if (options.period) {
    params.push(`period=${encodeURIComponent(options.period)}`);
  }
  if (options.language) {
    params.push(`language=${encodeURIComponent(options.language)}`);
  }
  return `${trimBase(base)}/api/v1/leaderboard?${params.join('&')}`;
}

export function pullBody({ deviceId, cursor, replayFromChangeId }) {
  const body = { deviceId, lastPulledChangeId: cursor };
  if (replayFromChangeId !== undefined && replayFromChangeId !== null) {
    body.replayFromChangeId = replayFromChangeId;
  }
  return JSON.stringify(body);
}
