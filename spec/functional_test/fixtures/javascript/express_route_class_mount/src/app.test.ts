import express from 'express';
import { AuthRoute } from './routes/auth.route';

const app = express();
const routes = [new AuthRoute()];
routes.forEach(route => app.use('/sandbox', route.router));
