const express = require('express');

const app = express();

const coupons = express.Router();
coupons.get('/active', (req, res) => res.send('coupons'));

const sharedTable = { '/coupons': coupons };
for (const [prefix, router] of Object.entries(sharedTable)) {
  app.use(prefix, router);
}

module.exports = { app, sharedTable };
