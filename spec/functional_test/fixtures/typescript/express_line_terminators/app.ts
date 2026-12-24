const express = require("express"); const app = express();
// app.get("/ghost", handler); app.get("/live", (req, res) => res.send("ok"));
// oldapp.post("/after-cr", (req, res) => res.send("ok"));
