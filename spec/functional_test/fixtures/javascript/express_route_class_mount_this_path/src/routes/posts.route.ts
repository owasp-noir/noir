import { Router } from 'express';

export class PostsRoute {
  public path = '/posts';
  public router = Router();

  constructor() {
    this.router.get(`${this.path}`, (req, res) => res.json([]));
    this.router.get(`${this.path}/:id`, (req, res) => res.json({ id: req.params.id }));
    this.router.put(`${this.path}/:id`, (req, res) => res.json(req.body));
  }
}
