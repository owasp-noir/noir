const express = require('express');

const app = express();

const invoices = express.Router();
invoices.get('/open', (req, res) => res.send('open'));

const mutable = { '/invoices': invoices };
mutable['/bills'] = invoices;
for (const [prefix, router] of Object.entries(mutable)) {
  app.use(prefix, router);
}

module.exports = app;
