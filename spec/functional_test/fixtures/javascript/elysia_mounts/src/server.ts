import { shared } from './kids/barrel'

Bun.serve({ port: 3003, fetch: shared.fetch })
