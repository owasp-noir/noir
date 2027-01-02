// loops whose rows are not certain: nothing is reported
const flags = [{ path: '/on', enabled: true }, { path: '/off', enabled: false }];
let table = [{ path: '/old' }];
const moved = [{ path: '/before' }];
const aliased = [{ path: '/first' }];
const grown = [{ path: '/grown' }];

exports.skipped = (server) => {
  for (const flag of flags) {
    if (!flag.enabled) continue;
    server.route({ method: 'GET', path: flag.path, handler: () => 'flag' });
  }
  table = [{ path: '/new' }];
  for (const row of table) server.route({ method: 'GET', path: row.path, handler: () => 'table' });
  moved.forEach((row) => { row.path = '/after'; });
  moved.forEach((row) => server.route({ method: 'GET', path: row.path, handler: () => 'moved' }));
  const first = aliased[0];
  first.path = '/renamed';
  aliased.forEach((row) => server.route({ method: 'GET', path: row.path, handler: () => 'aliased' }));
  ['/kept', '/dropped'].forEach((path) => {
    for (const drop of ['/dropped']) {
      if (drop === path) return;
    }
    server.route({ method: 'GET', path, handler: () => 'inner' });
  });
  grown.push({ path: '/more' });
  grown.forEach((row) => server.route({ method: 'GET', path: row.path, handler: () => 'grown' }));
};
