import restify from 'restify';
const server = restify.createServer();
server.get('/search', (req, res, next) => { res.send(req.query['\qterm']); next(); });
