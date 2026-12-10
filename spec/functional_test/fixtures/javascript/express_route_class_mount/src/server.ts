import healthRouter from './routes/health.route';
import App from '@/app';
import { AuthRoute } from '@routes/auth.route';
import { UsersRoute } from './routes/users.route';

const container = {
  resolve<T extends AuthRoute>(name: 'AuthRoute'): T {
    if (name !== 'AuthRoute') throw new Error('Unknown route');
    return new AuthRoute() as T;
  },
};
const routes = [container.resolve<AuthRoute>('AuthRoute'), new UsersRoute()];
const server = new App(routes);
server.app.use('/ops', healthRouter);
server.app.listen(3000);
