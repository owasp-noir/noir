const functions = require('@google-cloud/functions-framework')
const { http: handle } = require('@google-cloud/functions-framework')

functions.http('helloWorld', (req, res) => {
  res.send(greet(req.query.name, req.headers['x-lang']))
})
functions.cloudEvent('onUpload', event => save(event.data))
handle('health', health)
other.http('ignored', health)
