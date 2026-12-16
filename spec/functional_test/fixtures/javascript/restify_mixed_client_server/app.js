const restify = require('restify')
const clients = require('restify-clients')

const server = restify.createServer()
const client = clients.createJSONClient({ url: 'http://localhost:8080' })

server.get('/local/:id', (req, res, next) => {
  res.send({ id: req.params.id })
  return next()
})

client.get('/remote', (error, request, response, body) => {
  if (error) throw error
})
