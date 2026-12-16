import { schedule } from '@netlify/functions'

export const handler = async (event) => {
  return { statusCode: 200, body: event.queryStringParameters.page }
}

const example = "export const handler = schedule('@daily', async () => {})"
export const nightly = schedule('@daily', async () => { await cleanup() })
