import { Router } from 'express';

class HealthRoute {
  public router = Router();
  public path = '/health';

  constructor() {
    this.router.get('/live', (req, res) => res.json({}));
  }
}

export default new HealthRoute().router;
