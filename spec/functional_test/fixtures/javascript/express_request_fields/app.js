const express = require('express');
const app = express();

app.get('/texts', (req, res) => {
  const note = "req.query.sample req.headers.demo req.cookies.debug";
  const pattern = /req.query.pattern/;
  res.send(`req.query.example ${req.query.live}`);
});

app.get('/names', (req, res) => {
  const { anything } = req.queryString;
  res.json([otherreq.query.unrelated, cache.req.query.internal, req.query.$sort, req.query.page$size]);
});

app.post('/bindings', (req, res) => {
  const { title = 'a,b', 'x:y': label, user: { name }, ...rest } = req.body;
  const { limit = pick(1, 2), ...others } = req.query;
  res.json([title, label, name, limit, rest, others]);
});

app.get('/alias', (req, res) => {
  const q = req?.['query'] ?? {};
  const { nested } = q.filters;
  q.internal = 'ok';
  delete q.temporary;
  res.json([q?.[`page-size`], q . offset, nested]);
});

app.get('/writes', (req, res) => {
  req.query['derived'] = 'ok';
  delete req.query?.['removed'];
  req.query.page ||= '1';
  res.json([req.query['hasOwnProperty']('page'), req.query.size === 's', req.query?.[`sort-order`]]);
});
