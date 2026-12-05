const express = require('express');

const app = express();

const carts = express.Router();
carts.get('/current', (req, res) => res.send('cart'));

const logTable = { '/carts': carts };
for (const [prefix, router] of Object.entries(logTable)) {
  console.log('mounting', prefix);
  app.use(prefix, router);
}

module.exports = app;
