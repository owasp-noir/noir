import { forwardRef, Module } from '@nestjs/common';
import { RouterModule } from '@nestjs/core';
import { CoreModule } from './core.module';
import { FeatureModule } from './feature.module';
import { JobModule } from './modules';
import { workerRoutes } from './routes';

// The second app mounts a module of its own and serves the others as they are.
@Module({
  imports: [forwardRef(() => FeatureModule), CoreModule.forRoot(), JobModule, RouterModule.register(workerRoutes)],
})
export class WorkerModule {}
