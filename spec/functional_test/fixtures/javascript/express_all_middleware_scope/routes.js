// 다국어 주석
function registerOther(router, middleware) {
  router.all('/shadowed', middleware.prepare)
}

module.exports = async function (app, middleware) {
  app.all(/^\/api$/, middleware.prepare)
  app.get('/kept', (req, res) => res.send('ok'))
  registerOther(app, {
    prepare: (req, res) => res.send('other'),
  })
}
