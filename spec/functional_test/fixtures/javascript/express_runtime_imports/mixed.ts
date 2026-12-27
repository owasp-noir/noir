import { Router } from 'express';
const primary = Router();
export const secondary = Router();
primary.get('/home', (req, res) => res.send('home'));
secondary.post('/save', (req, res) => res.send('ok'));
export default primary;
