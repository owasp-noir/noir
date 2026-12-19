const express = require('express');
const app = express();

app.get('/history', (req, res) => {
  fetch('/archive');
  res.send('ok');
});

app.get('/export', (req, res) => {
  fetch('/reports', { method: 'POST' });
  res.send('ok');
});

app.get('/health', (req, res) => {
  fetch('/status');
  res.send('ok');
});
