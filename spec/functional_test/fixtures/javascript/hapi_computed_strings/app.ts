import Hapi from '@hapi/hapi';
const server = Hapi.server();
server.route({ method: 'GET', path: '/search', handler(req, h) { return [req.query['\uD83D\uDE80'], req.headers[`\${fixed}`]]; } });
