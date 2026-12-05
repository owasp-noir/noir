import { registerAudit } from './audit.js'

export function registerAdmin(r) {
  r.get('/stats', (ctx) => { ctx.body = 'stats' })
  registerAudit(r)
}
