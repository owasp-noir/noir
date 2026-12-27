import { Router } from 'express';
export type Model = string;
export const admin = Router();
admin.get('/status', (req, res) => res.send('ok'));
