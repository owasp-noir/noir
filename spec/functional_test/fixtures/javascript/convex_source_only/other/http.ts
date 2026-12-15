import { httpRouter } from 'convex/server'

const http = httpRouter()
http.route({ path: '/other-package', method: 'POST', handler: () => new Response('ignored') })
