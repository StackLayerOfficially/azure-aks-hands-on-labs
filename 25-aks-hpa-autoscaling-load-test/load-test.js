import http from 'k6/http';
import { check } from 'k6';

export const options = {
  stages: [
    { duration: '15s', target: 40 },
    { duration: '60s', target: 100 },
    { duration: '15s', target: 0 },
  ],
};

export default function () {
  const res = http.get('http://' + __ENV.APP_IP + '/');
  check(res, {
    'status is 200': function (r) {
      return r.status === 200;
    },
  });
}
