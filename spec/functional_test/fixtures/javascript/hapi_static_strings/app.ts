import Hapi from '@hapi/hapi';
const server = Hapi.server();
server.route({ method: 'G\x45T', path: '/\u0061pi/\uD83D\uDE80', handler(req, h) { return load(req.query['\qterm']); } });
