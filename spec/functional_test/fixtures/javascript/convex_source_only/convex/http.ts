import { httpRouter } from 'convex/server'

const http = httpRouter()
http.route({ path: '/source-only', method: 'GET', handler: () => new Response('ok') })

export default http
