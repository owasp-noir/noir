import middy from '@middy/core'
import route from '@middy/http-router'

const path = '/teams/{team}/users/{id}'
const handler = async (event: Event) => {
  const limit = event.queryStringParameters?.limit
  return loadUser(limit, event.headers['x-client'])
}
const users = [{ path, handler, method: 'GET' as const }]
const routes = [
  ...users,
  { method: 'POST', path: '/users/', handler: async event => {
    const { title } = JSON.parse(event.body)
    return saveUser(title)
  } },
  { method: 'ANY', path: '/files/{proxy+}', handler: serve },
] satisfies Route[]
export const main = middy().handler(route({ routes }))
