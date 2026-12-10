import { App } from './app';
import { AuthRoute } from './routes/auth.route';
import { UsersRoute } from './routes/users.route';

const server = new App([new AuthRoute(), new UsersRoute()]);
server.app.listen(3000);
