const express = require('express');

const app = express();

const wishlists = express.Router();
wishlists.get('/mine', (req, res) => res.send('wishlist'));

function legacyHandler(req, res) {
  res.send('legacy');
}

const mixedTable = { '/wishlists': wishlists, '/legacy': legacyHandler };
for (const [prefix, router] of Object.entries(mixedTable)) {
  app.use(prefix, router);
}

module.exports = app;
