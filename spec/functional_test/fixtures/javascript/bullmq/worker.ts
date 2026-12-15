import { Worker as QueueWorker } from 'bullmq';

new QueueWorker('inventory', async (job) => {
  const { force, payload: details } = job.data;
  return { id: job.data.itemId, priority: job.data['priority'], force, details };
});

export const processReports = async (job) => {
  return job.data.reportId;
};
new QueueWorker('reports', processReports);

const Unrelated = class Worker {};
new Unrelated('unrelated', () => undefined);

import { Queue } from 'bullmq';
const queue = new Queue('producer-only');
queue.add('refresh', { itemId: 'example' });
