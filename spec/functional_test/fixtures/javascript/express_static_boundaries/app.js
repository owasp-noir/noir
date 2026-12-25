const express = require('express');
const app = express();
app.use /* mounted */ ('/docs', express.static('docs'));
app.use(
  '/assets', express.static('public', { index: false })
);
app.use
  ('/images', express.static('images'));
const example = "app.use('/fake', express.static('public'))";
const hint = `app.use('/example', express.static('public'))`;
app.get('/live', (req, res) => res.send('ok'));
