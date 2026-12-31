import { httpRouter } from 'convex/server';
const http = httpRouter();
http.route({ ['method']: 'G\x45T', [`path`]: '/\u0061pi/\u{1f680}', handler });
http.route({ method: 'GET', path: `/dynamic/${id}`, handler });
http.route({ method: 'GET', path: '/overwritten', handler, ...runtime });
http.route({ ...runtime, method: 'POST', path: '/final', handler });
