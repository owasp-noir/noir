import express from 'express';
import { PostsRoute } from './routes/posts.route';

class App {
  public app = express();

  constructor(routes: PostsRoute[], apiPrefix = '/api/v1') {
    routes.forEach((route) => {
      this.app.use(apiPrefix, route.router);
    });
  }
}

new App([new PostsRoute()]).app.listen(3000);
