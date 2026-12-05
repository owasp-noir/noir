const express = require('express');

const app = express();

const users = express.Router();
users.get('/', (req, res) => res.send('users'));

const orders = express.Router();
orders.get('/:orderId', (req, res) => res.send(req.params.orderId));

const posts = express.Router({ mergeParams: true });
posts.get('/', (req, res) => res.send(req.params.id));
users.use('/:id/posts', posts);

const modules = { '/users': users, '/orders': orders };
for (const [prefix, router] of Object.entries(modules)) {
  app.use(prefix, router);
}

const health = express.Router();
health.get('/ping', (req, res) => res.send('pong'));
app.use('/health', health);

app.listen(3000);
