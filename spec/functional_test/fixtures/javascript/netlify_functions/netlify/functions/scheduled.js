import { schedule } from '@netlify/functions'

export const handler = schedule('@daily', async () => {
  await cleanup()
})
