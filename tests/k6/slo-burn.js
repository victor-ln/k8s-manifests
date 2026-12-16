import http from 'k6/http';

const target = __ENV.TARGET_URL || 'http://podinfo.poc.svc.cluster.local:9898';
const errorPct = Number(__ENV.ERROR_PCT || 20);
const delayPct = Number(__ENV.DELAY_PCT || 0);
const delaySeconds = parseInt(__ENV.DELAY_S || '1', 10);
const rate = parseInt(__ENV.RATE || '10', 10);
const duration = __ENV.DURATION || '15m';

export const options = {
  scenarios: {
    burn: {
      executor: 'constant-arrival-rate',
      rate: rate,
      timeUnit: '1s',
      duration: duration,
      preAllocatedVUs: Math.max(5, rate * (1 + delaySeconds)),
      maxVUs: Math.max(20, 2 * rate * (1 + delaySeconds)),
    },
  },
  summaryTrendStats: ['avg', 'p(95)', 'p(99)', 'max'],
};

export default function () {
  const draw = Math.random() * 100;
  if (draw < errorPct) {
    http.get(`${target}/status/500`, { tags: { kind: 'error' } });
  } else if (draw < errorPct + delayPct) {
    http.get(`${target}/delay/${delaySeconds}`, { tags: { kind: 'delay' } });
  } else {
    http.get(`${target}/`, { tags: { kind: 'ok' } });
  }
}
