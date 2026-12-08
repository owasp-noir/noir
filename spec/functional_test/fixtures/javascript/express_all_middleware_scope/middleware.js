const middleware = module.exports
middleware.prepare = function (req, res, next) {
  res.locals.isAPI = true
  next()
}
