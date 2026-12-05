export function registerBilling(r) {
  r.get('/invoices/:id', (ctx) => { ctx.body = ctx.params.id })
}
