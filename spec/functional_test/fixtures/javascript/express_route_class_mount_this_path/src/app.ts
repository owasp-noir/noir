import express, { Router } from 'express';
import { PostsRoute } from './routes/posts.route';

class App {
  public app = express();

  constructor(routes: PostsRoute[], apiPrefix = '/api/v1') {
    routes.forEach((route) => {
      this.app.use(apiPrefix, route.router);
    });
  }
}

const server = new App([new PostsRoute()]);
const app = server.app;
const parent = Router();
app.use('/outer', parent);
const routes = [new PostsRoute()];
routes.forEach(route => parent.use('/nested', route.router));

function mountDynamic(routes: PostsRoute[], apiPrefix: string) {
  routes.forEach(route => app.use(apiPrefix, route.router));
}
mountDynamic(routes, process.env.API_PREFIX!);
server.app.listen(3000);
