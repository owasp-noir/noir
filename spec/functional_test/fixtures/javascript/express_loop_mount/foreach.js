const express = require('express');

const app = express();

const reports = express.Router();
reports.get('/daily', (req, res) => res.send('daily'));

const audits = express.Router();
audits.get('/', (req, res) => res.send('audits'));

const table = { '/reports': reports, '/audits': audits };
Object.entries(table).forEach(([prefix, router]) => app.use(prefix, router));

const extras = express.Router();
extras.get('/info', (req, res) => res.send('info'));

const extraTable = [['/extras', extras]];
extraTable.forEach(([prefix, router]) => {
  app.use(prefix, router);
});

module.exports = app;
