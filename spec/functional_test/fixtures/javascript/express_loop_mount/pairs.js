const express = require('express');
const { Router } = require('express');

const app = express();

const items = Router();
items.post('/', (req, res) => res.send('created'));

const tags = Router();
tags.get('/:tag', (req, res) => res.send(req.params.tag));

const routes = [['/items', items], ['/tags', tags]];
for (const [path, r] of routes) app.use(path, r);

const books = express.Router();
books.get('/', (req, res) => res.send('books'));

const authors = express.Router();
authors.get('/', (req, res) => res.send('authors'));

for (const [p, r] of Object.entries({ '/books': books, '/authors': authors })) {
  app.use(p, r);
}

module.exports = app;
