const router = require('@middy/http-router')
const unused = [{ method: 'PUT', path: '/unused', handler: update }]
exports.handler = router([
  { method: 'GET', path: '/', handler: status },
  { 'method': 'DELETE', 'path': '/users/{id}', handler: remove }
])
