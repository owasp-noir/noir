const express = require('express');
const { resource } = require('./helpers');

const router = express.Router();
const ok = (req, res) => res.send('ok');
const itemsCtl = { list: ok, create: ok, show: ok, update: ok, remove: ok };

resource(router, '/items', itemsCtl);

module.exports = router;
