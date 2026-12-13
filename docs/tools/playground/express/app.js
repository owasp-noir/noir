const express = require("express");
const app = express();
app.use(express.json());

app.get("/books", (req, res) => {
  res.json({ author: req.query.author });
});

app.get("/books/:id", (req, res) => {
  res.json({ id: req.params.id });
});

app.post("/books", (req, res) => {
  const { title, author } = req.body;
  res.status(201).json({ title, author });
});

app.listen(3000);
