import { Router } from 'express';
import type { Routes } from '../interfaces/routes.interface';

export class UsersRoute implements Routes {
  public router: Router = Router();
  public path = '/users';

  constructor() {
    this.initializeRoutes();
  }

  private initializeRoutes() {
    this.router.get('/', (req, res) => res.json([]));
    this.router.get('/:id', (req, res) => res.json({ id: req.params.id }));
    this.router.post('/', (req, res) => res.status(201).json(req.body));
    this.router.delete('/:id', (req, res) => res.status(204).end());
  }
}
