import { JobModule, MountedModule, ShadowModule, SharedModule } from './modules';

export const routes = [
  { path: 'site', module: SharedModule },
  { path: 'only', module: MountedModule },
];
export const shadowRoutes = [{ path: 'fshadow', module: ShadowModule }];
export const workerRoutes = [{ path: 'jobs', module: JobModule }];
