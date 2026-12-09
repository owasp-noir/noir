import express from "express";
import { basePath } from "./config";

const app = express();

app.get(`${basePath}/health`, (_req, res) => res.send("ok"));

export default app;
