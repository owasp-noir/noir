import express from 'express';
const app = express();
app.get('/s\x65arch', (req, res) => res.json(load([req.query[0], req . query . term])));
