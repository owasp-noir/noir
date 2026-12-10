import express from 'express';
import type { Routes } from './interfaces/routes.interface';

export class App {
  public app: express.Application;

  constructor(routes: Routes[], apiPrefix = '/api/v1') {
    this.app = express();
    this.app.use(express.json());
    this.initializeRoutes(routes, apiPrefix);
  }

  private initializeRoutes(routes: Routes[], apiPrefix: string) {
    routes.forEach((route) => {
      this.app.use(apiPrefix + route.path, route.router);
    });
  }
}
