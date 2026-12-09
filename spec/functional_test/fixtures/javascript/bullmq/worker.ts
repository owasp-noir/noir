import { Worker as QueueWorker } from 'bullmq';

new QueueWorker('inventory', async (job) => {
  const { force, payload: details } = job.data;
  return { id: job.data.itemId, priority: job.data['priority'], force, details };
});

const Unrelated = class Worker {};
new Unrelated('unrelated', () => undefined);

import { Queue } from 'bullmq';
const queue = new Queue('producer-only');
queue.add('refresh', { itemId: 'example' });
