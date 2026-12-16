const { Server } = require('socket.io')
const io = new Server()

const admin = io . of ('/admin')
admin . on ('connection', (client) => {
  client . on ('update', () => {})
})

io . of ('/audit') . on ('connection', (peer) => {
  peer . on ('record', () => {})
})

io . on ('connection', (socket) => {
  socket . on ('publish', () => {})
})

module.exports = { io }
