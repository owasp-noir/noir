import { Router } from 'express';
import type { Routes } from '../interfaces/routes.interface';

export class AuthRoute implements Routes {
  public router: Router = Router();
  public path = '/auth';

  constructor() {
    this.router.post('/login', (req, res) => res.json({}));
    this.router.post('/logout', (req, res) => res.json({}));
  }
}
