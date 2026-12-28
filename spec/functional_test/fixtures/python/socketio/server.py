import socketio as io
from flask_socketio import SocketIO as Hub, Namespace

sio = io.AsyncServer()
hub = Hub()
ROOM = '/chat'


def pong():
    return 'pong'


@sio.event
async def ping(sid):
    return pong()


@sio.on('post message', namespace=ROOM)
async def post(sid, data):
    await sio.emit('broadcast', data)


@hub.on('join', '/rooms')
def join(data):
    pass


@hub.event(namespace='/chat')
def typing(data):
    pass


class Admin(Namespace):
    def on_connect(self):
        pass

    def on_notice(self, data):
        pass


hub.on_namespace(Admin('/admin'))
hub.on_event('leave', join, '/rooms')
sio.on('reply', handler=post)


@sio.event
async def disconnect(sid, reason):
    pass


client = io.AsyncClient()


@client.on('broadcast')
async def listen(data):
    pass
