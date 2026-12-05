export function registerAudit(target) {
  target.get('/audit/logs', (ctx) => { ctx.body = 'logs' })
}
