const { io } = require('./server')
io . on ('connection', (socket) => {
  socket . on ('sync', () => {})
  socket.emit('ready')
})
