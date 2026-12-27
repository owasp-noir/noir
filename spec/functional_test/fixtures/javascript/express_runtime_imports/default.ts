import { Router } from 'express';
const router = Router();
router.get('/read', (req, res) => res.send('ok'));
export default router;
