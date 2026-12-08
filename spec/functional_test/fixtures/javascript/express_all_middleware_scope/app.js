const express = require('express')
const register = require('./routes')
const middleware = require('./middleware')
const app = express()

register(app, middleware)
